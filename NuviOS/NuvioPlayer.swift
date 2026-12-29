import SwiftUI
import Combine
import AVFoundation
import MediaPlayer

// MARK: - Engine

/// The app's own player: one screen, one set of controls, for every stream.
///
/// It does not decode anything itself. Two engines sit behind `PlaybackEngine`,
/// and this model drives whichever is running:
///
/// - `AetherPlaybackEngine` is the one every stream is opened on. FFmpeg
///   demuxes, so the addon protocol's Matroska, HEVC, AC3 and VP9 all open, and
///   VideoToolbox and AVPlayer decode and present, so Dolby Vision switches the
///   panel, Atmos is passed through rather than decoded to PCM, and tvOS Match
///   Content works. It draws no subtitles; the app composites them itself.
/// - `VLCPlaybackEngine` is the fallback, and it is why libvlc is still here at
///   all: it opens things nothing else will. A source the first engine cannot
///   start is retried on it before the failover queue moves on, so a format only
///   libvlc knows still plays — one source, two chances.
///
/// What the viewer touches is modelled on AVKit's player, because that is the
/// player every one of these people already knows: the same transport, the same
/// scrubber, the same volume and speed and track menus, the same keyboard
/// shortcuts, the same hold-to-skim and press-and-hold-for-2×. AVKit's own
/// controls only drive an `AVPlayer`, so they are rebuilt here rather than
/// adopted.
@MainActor
final class NuvioPlayerModel: NSObject, ObservableObject {
    enum Phase: Equatable {
        case opening
        case playing
        case paused
        case ended
        case failed(String)
    }

    @Published private(set) var phase: Phase = .opening
    /// Distinct from `.opening`: the stream is running but has stalled for
    /// more data, which is worth a spinner but not a state change.
    @Published private(set) var isBuffering = false
    /// Something has been on screen, so a later wait is a hiccup, not a start.
    @Published private(set) var hasShownPicture = false
    /// The stream is ready and paused on its first frame while the NuviOS intro
    /// plays over it.
    @Published private(set) var isHoldingForIntro = false
    private var introDone = false
    private var wantsIntro: Bool {
        !introDone && request?.usesCinemaLoading == true && PreRollSettings.shared.nuviosIntroURL != nil
    }
    private var bufferingDelay: Task<Void, Never>?
    @Published private(set) var duration: Double?
    @Published private(set) var isSeekable = true
    /// When the picture started, so a stream that hasn't said how long it is
    /// yet can be told from one that never will.
    private var playingSince: Date?

    var isLiveChannel: Bool { request?.isLiveChannel == true }

    /// A channel rather than a file: nothing to seek within, and no end.
    ///
    /// Both halves are needed, and so is the wait. libvlc reports neither a
    /// length nor seekability at the instant a file opens — it hasn't parsed
    /// enough of it to know — so a film that answers a second later was being
    /// labelled LIVE on the strength of the one moment it couldn't answer.
    /// Anything with a duration is a recording, whatever else it claims.
    var isLive: Bool {
        if isLiveChannel { return true }
        guard duration == nil, !isSeekable else { return false }
        guard let playingSince else { return false }

        return Date().timeIntervalSince(playingSince) > Self.liveVerdictDelay
    }

    /// How long a stream is given to say how long it is before it is taken at
    /// its word that it has no end.
    private static let liveVerdictDelay: TimeInterval = 4
    @Published var currentTime: Double = 0

    /// The episode's intro, recap and credits, once IntroDB has answered.
    @Published private var skipSegments: [SkipSegment] = []
    private var skipFetch: Task<Void, Never>?
    /// The one just skipped. The engine can report an old time or two while it
    /// seeks, which would flash the button back up.
    private var justSkipped: (segment: SkipSegment, at: Date)?

    /// The intro or recap playing right now, if it can be skipped.
    var activeSkip: SkipSegment? {
        guard hasShownPicture, !isHoldingForIntro, !isScrubbing, isSeekable, let duration else { return nil }
        guard SkipIntroSetting.isEnabled,
              let segment = skipSegments.first(where: { $0.kind != .credits && $0.end < duration && $0.offersSkip(at: currentTime) })
        else { return nil }
        if let justSkipped, justSkipped.segment == segment,
           Date().timeIntervalSince(justSkipped.at) < 3 { return nil }
        return segment
    }

    /// With no credits time to go on, the last moments stand in for them.
    private static let assumedCredits: Double = 30

    /// The credits are rolling and another episode follows.
    var offersNextEpisode: Bool {
        guard request?.nextEpisode != nil, hasShownPicture, !isHoldingForIntro, !isScrubbing,
              isSeekable, let duration, duration >= Self.placeholderCeiling else { return false }
        // A time from a longer or shorter cut of the episode is no use here.
        let known = skipSegments.first { $0.kind == .credits }?.start
        let start = known.flatMap { $0 > duration * 0.7 && $0 < duration ? $0 : nil }
            ?? duration - Self.assumedCredits
        return currentTime >= start
    }

    /// Leaving during the credits counts as having watched the episode, or it
    /// would sit on Continue Watching with a minute to go.
    private var countsAsFinished = false

    func markFinished() { countsAsFinished = true }

    func skip(_ segment: SkipSegment) {
        justSkipped = (segment, Date())
        seek(toSeconds: segment.end)
    }

    private func loadSkipSegments(for request: PlaybackRequest) {
        guard let lookup = request.skipLookup else { return }
        skipFetch = Task { [weak self] in
            let found = await SkipSegments.fetch(lookup)
            guard !Task.isCancelled else { return }
            self?.skipSegments = found
        }
    }

    @Published private(set) var audioTracks: [MediaTrack] = []
    @Published private(set) var textTracks: [MediaTrack] = []
    @Published private(set) var rate: Float = 1
    @Published private(set) var fit: VideoFit = .fit

    /// The cues the running engine expects this app to draw. Empty while the
    /// libvlc fallback is playing, which burns its own into the picture.
    @Published private(set) var subtitleCues: [HostSubtitleCue] = []

    /// 0…1, mirroring AVKit's volume slider.
    @Published private(set) var volume: Double = 1
    @Published private(set) var isMuted = false

    /// Track alignment, in seconds. AVKit has no equivalent, but a mismatched
    /// muxed subtitle is common enough in this app's sources to be worth a dial.
    /// Only the fallback engine carries these; `supportsTrackAlignment` says so
    /// and the menu hides them on the one that doesn't.
    @Published private(set) var subtitleDelay: Double = 0
    @Published private(set) var audioDelay: Double = 0
    @Published private(set) var subtitleScale: Double = SubtitleMemory.scale
    @Published private(set) var supportsTrackAlignment = false

    /// True while the viewer is holding the picture down to run at 2×, the way
    /// the TV app skims forward.
    @Published private(set) var isBoosting = false

    /// Shown briefly when playback resumed part-way, or when subtitles were
    /// switched on because the audio wasn't in the viewer's language.
    @Published var notice: String?

    var isPlaying: Bool { phase == .playing }

    /// How likely the source being opened is to start, once it is known which.
    var loadChance: Int? { LoadChance.shared.percent(opening: currentAddress) }

    /// Held while the viewer drags the scrubber so incoming time updates
    /// don't fight the thumb.
    var isScrubbing = false

    /// The engine currently decoding. Swapped, not reconfigured, when a source
    /// has to be retried on the fallback.
    private var engine: PlaybackEngine!
    /// The one the fallback is fallen back *from*, kept alive across the swap
    /// so a second source in the queue starts on it again — the next address is
    /// a different file and deserves the better path of its own accord.
    private var preferredEngineFailed = false
    /// Whether the address being opened has already had its second chance.
    private var hasTriedFallbackForCurrentSource = false

    private var request: PlaybackRequest?
    private var hasStarted = false
    private var hasAppliedTrackPreference = false
    private var didSeekToResumePoint = false
    private var noticeDismissal: Task<Void, Never>?

    /// Sources still to try, best first, consumed as each one fails.
    private var alternates: [PlaybackAlternate] = []
    private var nextTorrents: [Stream] = []
    /// Where to pick up after a failover, so a swapped source resumes on the
    /// frame the dead one stopped at rather than at the resume point on disk —
    /// which is rounded to the second and not written at all in the first
    /// half-minute of a title.
    private var pendingResume: Double?
    /// Fires if a source never gets as far as playing. A host that accepts a
    /// connection and then says nothing at all is reported by neither engine as
    /// an error or a state change, so without this a dead source hangs on the
    /// spinner indefinitely — which is the failure this whole queue exists for.
    private var openWatchdog: Task<Void, Never>?
    private var freezeWatch: Task<Void, Never>?
    /// The in-flight pre-open dial of the current address. Cancelled whenever
    /// the engine is pointed somewhere else, so a late verdict can never speak
    /// for a source that is no longer being opened.
    private var linkCheck: Task<Void, Never>?
    /// The address the engine was last pointed at, so a re-request can tell
    /// the fresh answers from the one that just died.
    private var currentAddress: URL?
    /// The headers it was opened with, so the retry on the other engine opens
    /// the identical request rather than a bare one.
    private var currentHeaders: [String: String] = [:]
    /// Whether the addons have already been asked again for this title. One
    /// re-request per player; see `reRequest`.
    private var hasReRequested = false
    /// An address this app resolved itself, and when. Trusted only while it is
    /// young: minutes later it is no better than any other link.
    private var minted: (url: URL, at: Date)?
    /// How long a self-minted address is taken on trust.
    private static let mintedTrustSeconds: Double = 120

    /// The surface both engines draw into. Held rather than read back off the
    /// engine, because the two hold it differently and the swap needs it.
    private weak var surface: PlatformView?

    private func isFreshlyMinted(_ url: URL) -> Bool {
        guard let minted, minted.url == url else { return false }
        return Date().timeIntervalSince(minted.at) < Self.mintedTrustSeconds
    }
    /// How long a source gets to produce a picture before its turn is over.
    private static let openTimeout: Double = 12
    private static let torrentOpenTimeout: Double = 40
    private static let resumeOpenTimeout: Double = 25
    /// The rate to go back to when a press-and-hold ends.
    private var rateBeforeBoost: Float = 1
    /// The last whole second the once-a-second work ran for.
    ///
    /// An engine reports the time several times a second. The Now Playing panel
    /// and the resume point both move in whole seconds, so running them on
    /// every tick burns power to produce the same answer repeatedly — and the
    /// Now Playing write is a round trip to another process.
    private var lastTickSecond = -1

    /// The speeds AVKit's own speed menu offers.
    static let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]
    /// AVKit skips by ten, and so does every remote command the system sends.
    static let skipInterval: Double = 10

    // MARK: Lifecycle

    func open(_ request: PlaybackRequest, into view: PlatformView) {
        guard !hasStarted else { return }
        hasStarted = true
        PlayerMetrics.markOpen()
        lastTickSecond = -1
        self.request = request
        self.surface = view
        alternates = request.alternates
        nextTorrents = request.nextTorrents
        minted = request.mintedAt.map { (request.url, $0) }

        configureAudioSession()
        // Claimed before the link check so that `retry` and the failover queue
        // both have a surface to draw on even if the first address never gets
        // as far as `start`.
        useEngine(makePreferredEngine(), into: view)
        load(url: request.url, headers: request.headers, into: view)

        readVolume()
        configureRemoteCommands()
        loadSkipSegments(for: request)
    }

    /// The engine every source is opened on, unless the device cannot build it.
    private func makePreferredEngine() -> PlaybackEngine {
        return AetherPlaybackEngine() ?? VLCPlaybackEngine()
    }

    /// Points the model at an engine and gives it the surface.
    private func useEngine(_ next: PlaybackEngine, into view: PlatformView) {
        if let engine, engine !== next {
            engine.delegate = nil
            engine.teardown()
        }
        engine = next
        next.delegate = self
        next.attach(to: view)
        supportsTrackAlignment = next.supportsTrackAlignment
        // A dial the new engine cannot honour must not keep reading as though
        // it were applied.
        if !next.supportsTrackAlignment {
            subtitleDelay = 0
            audioDelay = 0
        }
        _ = next.setSubtitleScale(subtitleScale)
    }

    /// Checks an address is still good, then points the engine at it.
    ///
    /// Shared by the first open, by `retry`, and by each failover, so all three
    /// start a source exactly alike — including the check. A link the host has
    /// disowned is handed straight to the next source rather than spending the
    /// twelve-second open watchdog on a request that has already been answered.
    private func load(url: URL, headers: [String: String], into view: PlatformView) {
        linkCheck?.cancel()
        // A fresh address gets the preferred engine again even if the last one
        // ended up on the fallback: this is a different file.
        hasTriedFallbackForCurrentSource = false
        if preferredEngineFailed == false, engine is VLCPlaybackEngine,
           let preferred = AetherPlaybackEngine() {
            useEngine(preferred, into: view)
        }

        // An address this app minted moments ago is one it already knows the
        // provider honours; dialling it again before opening it would spend a
        // round trip to learn what was just learned. This is the whole saving
        // on a resolve-then-play: the picture starts on the first request.
        guard !isFreshlyMinted(url) else {
            start(url: url, headers: headers, into: view)
            return
        }

        guard StreamLinkCheck.canCheck(url) else {
            start(url: url, headers: headers, into: view)
            return
        }

        linkCheck = Task { [weak self] in
            // The audition dialled this address moments ago and the host
            // answered. Asking again would spend a round trip before the
            // picture to learn what is already known — and would count as one
            // more request against a host that rate-limits them.
            if await StreamProbeLedger.shared.answeredRecently(url) {
                guard !Task.isCancelled, let self else { return }
                self.start(url: url, headers: headers, into: view)
                return
            }

            let verdict = await StreamLinkCheck.verify(url: url, headers: headers)
            // A later load — a failover, a retry, or the viewer closing the
            // player — cancels this task, so reaching here means the verdict
            // still speaks for the address being opened.
            guard !Task.isCancelled, let self else { return }

            guard let message = verdict.failureMessage else {
                self.start(url: url, headers: headers, into: view)
                return
            }
            // A dead link is asked for again before anything is given up on:
            // the source the viewer chose is almost always still on offer, it
            // is only the address that has gone off. A link the *host* has
            // disowned is not an engine's problem, so the fallback is not
            // tried here — no decoder fixes a 404.
            if await self.reRequest(replacing: url, into: view) { return }
            if !self.failOver(reason: "link check: \(verdict)", into: view) {
                self.phase = .failed(message)
            }
        }
    }

    /// Points the engine at one address, unconditionally.
    private func start(url: URL, headers: [String: String], into view: PlatformView) {
        currentAddress = url
        currentHeaders = headers

        // Where this source should begin, decided *before* the engine opens it.
        //
        // Resuming used to be a second act: the file opened at zero, filled its
        // cache from the top of the file, reported a length, and only then was
        // seeked — which threw that cache away, issued a fresh ranged request
        // at the real offset, and filled it again. A viewer picking up an hour
        // into a film paid for two openings to watch one. Both engines take the
        // position into the open instead, so nothing is fetched that nobody
        // watches.
        let resumeTarget = pendingResumeTarget()
        announceResumeWhenPlaying = nil
        if let resumeTarget {
            // The transport bar should read the resume point from the first
            // frame rather than counting up from zero to meet it.
            currentTime = resumeTarget
            didSeekToResumePoint = true
            pendingResume = nil
            announceResumeWhenPlaying = resumeTarget
        }

        engine.attach(to: view)
        // Silent until the intro is over, or a moment of the film is heard
        // between its first frame and the pause.
        if wantsIntro { engine.isMuted = true }
        engine.open(url: url, headers: headers, startAt: resumeTarget)
        startOpenWatchdog()
    }

    func stop() {
        recordProgress(final: true)
        LoadChance.shared.abandon()
        noticeDismissal?.cancel()
        openWatchdog?.cancel()
        freezeWatch?.cancel()
        linkCheck?.cancel()
        skipFetch?.cancel()
        engine?.delegate = nil
        engine?.teardown()
        let centre = MPRemoteCommandCenter.shared()
        centre.playCommand.removeTarget(nil)
        centre.pauseCommand.removeTarget(nil)
        centre.togglePlayPauseCommand.removeTarget(nil)
        centre.skipForwardCommand.removeTarget(nil)
        centre.skipBackwardCommand.removeTarget(nil)
        centre.changePlaybackPositionCommand.removeTarget(nil)
        centre.changePlaybackRateCommand.removeTarget(nil)
        centre.nextTrackCommand.removeTarget(nil)
        centre.previousTrackCommand.removeTarget(nil)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if !os(macOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    /// Reopens the same stream after a failure, from the top of the engine.
    func retry() {
        guard let request, let view = surface else { return }
        hasStarted = false
        hasAppliedTrackPreference = false
        didSeekToResumePoint = false
        // The viewer asked for this one again, so give it the queue afresh
        // rather than resuming a walk that already gave up — and let it earn a
        // new re-request too, since time has passed since the last one. The
        // engine choice is reset with it: a source that only failed because the
        // link was cold deserves the better path again.
        alternates = request.alternates
        nextTorrents = request.nextTorrents
        hasReRequested = false
        preferredEngineFailed = false
        pendingResume = currentTime > 1 ? currentTime : nil
        phase = .opening
        engine.halt()
        open(request, into: view)
    }

    // MARK: Keeping it playing

    /// The second chance every address gets: the same URL, the other engine.
    ///
    /// This is what "keep libvlc as the fallback" means in practice. The two
    /// engines fail on genuinely different things — one on a container FFmpeg's
    /// demuxer or VideoToolbox won't take, the other on a stream libvlc's own
    /// demuxer chokes on — so a source is only really dead once both have said
    /// no. It costs one more open on a source that was going to fail anyway,
    /// and it is spent before the failover queue, because the viewer picked
    /// *this* source.
    ///
    /// Returns false when the address has already had its second chance.
    private func fallBackToOtherEngine(reason: String) -> Bool {
        guard !hasTriedFallbackForCurrentSource,
              let url = currentAddress,
              let view = surface,
              engine is AetherPlaybackEngine else { return false }

        hasTriedFallbackForCurrentSource = true
        // Every later source in this queue starts on the fallback too. If the
        // preferred engine could not open one address from a provider, the rest
        // of that provider's list is usually the same carriage.
        preferredEngineFailed = true

        print("[player] \(type(of: engine!).name) could not play this (\(reason)); retrying on \(VLCPlaybackEngine.name)")

        // Held across the swap: the position is the viewer's, not the engine's.
        // A resume that never produced a picture still counts — the clock reads
        // zero while an open is pending, which is how a slow resume restarted
        // the film from the top.
        pendingResume = pendingResume ?? announceResumeWhenPlaying ?? (currentTime > 1 ? currentTime : nil)
        hasAppliedTrackPreference = false
        didSeekToResumePoint = false
        phase = .opening
        isBuffering = true
        duration = nil
        // A new source is asked afresh whether it has an end; the one it
        // replaced says nothing about it.
        isSeekable = true
        playingSince = nil
        subtitleCues = []

        engine.halt()
        useEngine(VLCPlaybackEngine(), into: view)
        start(url: url, headers: currentHeaders, into: view)
        return true
    }

    /// Moves to the next source in the queue, holding the viewer's place.
    ///
    /// Nothing is announced. From the seat this looks like the film pausing to
    /// buffer, which is what a viewer expects when a stream hiccups — and
    /// unlike an error screen, it does not need answering.
    ///
    /// Returns false when the queue is spent and the failure is real.
    @discardableResult
    /// `view` is passed in when the engine has not been pointed at a surface
    /// yet — the very first source can fail its link check before `start` ever
    /// claims one, and its alternates deserve the same walk.
    private func failOver(reason: String, into view: PlatformView? = nil) -> Bool {
        guard !(alternates.isEmpty && nextTorrents.isEmpty), let view = view ?? surface else { return false }

        LoadChance.shared.sourceFailed(url: currentAddress)
        // Taken before the engine is torn down, since stopping resets the clock.
        let resumeAt = pendingResume ?? announceResumeWhenPlaying ?? (currentTime > 1 ? currentTime : nil)

        print("[player] failing over (\(reason)); \(nextTorrents.count) torrent(s), \(alternates.count) other source(s) left")

        pendingResume = resumeAt
        hasAppliedTrackPreference = false
        didSeekToResumePoint = false
        phase = .opening
        isBuffering = true
        duration = nil
        // A new source is asked afresh whether it has an end; the one it
        // replaced says nothing about it.
        isSeekable = true
        playingSince = nil
        subtitleCues = []

        engine.halt()
        openWatchdog?.cancel()
        if nextTorrents.isEmpty {
            let next = alternates.removeFirst()
            load(url: next.url, headers: next.headers, into: view)
        } else {
            openNextTorrent(into: view)
        }
        return true
    }

    /// Opens the next torrent in the queue, and the one after it if that one
    /// gives nothing; then whatever `failOver` has left.
    private func openNextTorrent(into view: PlatformView) {
        linkCheck?.cancel()
        let season = request?.season, episode = request?.episode
        linkCheck = Task { [weak self] in
            while let self, !self.nextTorrents.isEmpty {
                let stream = self.nextTorrents.removeFirst()
                guard let magnet = TorrentPlayback.magnet(for: stream) else { continue }
                let opened = try? await TorrentPlayback.shared.open(
                    magnet: magnet, fileIndex: stream.fileIdx, season: season, episode: episode, status: { _ in }
                )
                guard !Task.isCancelled else {
                    // Closed meanwhile, so nobody is left to stop it.
                    if opened != nil { TorrentPlayback.shared.stop() }
                    return
                }
                guard let opened else {
                    LoadChance.shared.record(LoadChance.kind(of: stream), started: false)
                    continue
                }
                LoadChance.shared.begin(url: opened.url, kind: LoadChance.kind(of: stream))
                self.load(url: opened.url, headers: [:], into: view)
                return
            }
            guard !Task.isCancelled, let self else { return }
            if !self.failOver(reason: "no torrent left", into: view) {
                self.exhausted("This title wouldn't load. Try a different source.")
            }
        }
    }

    /// Asks the addons for this title again and reopens on a fresh address.
    ///
    /// This is the cure a failover queue cannot be: when a list has sat long
    /// enough for the chosen link to expire, the runners-up were minted in the
    /// same breath and are usually just as dead. So the whole queue is rebuilt
    /// from the new answers, with the viewer's own source back on top.
    ///
    /// Once per player. A re-request that comes back with an address that is
    /// also refused has nothing more to offer, and asking a third time would
    /// only spend the viewer's evening on it.
    ///
    /// Returns false when there is nothing to re-request, or when the answer
    /// held no address that wasn't the dead one.
    private func reRequest(replacing dead: URL, into view: PlatformView) async -> Bool {
        guard !hasReRequested, let refresh = request?.refresh else { return false }
        hasReRequested = true

        // Nothing is announced, for the same reason a failover isn't: from the
        // seat this is the spinner it was already showing. The notice banner
        // carries a "Start over" button, which is the wrong offer here.
        phase = .opening
        isBuffering = true

        // The straight line first: a source with debrid instructions can have
        // a brand-new address minted on demand, without an addon in the middle
        // deciding how fresh an answer to give.
        if let reminted = await refresh.reResolve(), reminted.url != dead {
            print("[player] re-minted the download link")
            minted = (reminted.url, Date())
            pendingResume = pendingResume ?? (currentTime > 1 ? currentTime : nil)
            load(url: reminted.url, headers: reminted.headers, into: view)
            return true
        }

        let answers = await refresh.freshSources()
        // The one thing worth saying out loud when this fails: whether the
        // addons actually produced a different address, or handed back the
        // same dead one — which is a fault at the source, not here.
        var fresh = answers.filter { $0.url != dead }
        print("[player] re-requested \(refresh.id): \(answers.count) source(s), \(fresh.count) not the dead link")
        // The engine may have been pointed elsewhere while the addons were
        // being asked.
        guard !Task.isCancelled else { return true }
        guard !fresh.isEmpty else { return false }

        let first = fresh.removeFirst()
        // Anything still queued from the old list is of the same vintage as
        // the link that just expired; the new answers replace it outright.
        alternates = fresh
        pendingResume = pendingResume ?? (currentTime > 1 ? currentTime : nil)
        load(url: first.url, headers: first.headers, into: view)
        return true
    }

    /// The end of the queue. Before the viewer is shown an error, the addons
    /// get one last ask: a link that expired mid-film fails here just as one
    /// that expired before it started fails at the check, and both are fixed
    /// by the same fresh address.
    private func exhausted(_ message: String) {
        LoadChance.shared.sourceFailed(url: currentAddress)
        guard !hasReRequested,
              request?.refresh != nil,
              let view = surface,
              let dead = currentAddress else {
            phase = .failed(message)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let recovered = await self.reRequest(replacing: dead, into: view)
            if !recovered {
                self.phase = .failed(message)
            }
        }
    }

    /// A source that has been given its chance and produced no picture is
    /// treated exactly like one that errored — including its second chance on
    /// the other engine, since an engine that hangs on an open is the most
    /// common way one of the two refuses a container without saying so.
    private func startOpenWatchdog() {
        openWatchdog?.cancel()
        openWatchdog = Task { [weak self] in
            // Opening deep into a file costs a ranged read at a far offset,
            // which a debrid host can take a good while to answer; a resume
            // gets longer before it is written off.
            // A torrent is only opened once it is arriving, so a slow start is
            // the swarm fetching the right part, not a dead source.
            let isTorrent = self?.currentAddress?.host == "127.0.0.1"
            let wait = isTorrent ? Self.torrentOpenTimeout
                : self?.announceResumeWhenPlaying == nil ? Self.openTimeout : Self.resumeOpenTimeout
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self, self.phase == .opening else { return }
            let reason = "no picture in \(Int(wait))s"
            if self.fallBackToOtherEngine(reason: reason) { return }
            if !self.failOver(reason: reason) {
                self.exhausted(
                    "This stream didn't start. The source may be offline, or too slow to play."
                )
            }
        }
    }

    // MARK: Transport

    /// The intro ended or was skipped: the film carries on from its first frame.
    func finishIntro() {
        guard isHoldingForIntro else { return }
        introDone = true
        isHoldingForIntro = false
        engine.isMuted = false
        // A source that died during the intro is already being replaced; the
        // next one starts by itself.
        guard engineReadyBehindIntro else { return }
        engineReadyBehindIntro = false
        engine.play()
        engineDidStartPlaying(engine)
    }

    /// The engine under the intro has a picture, as opposed to being reopened.
    private var engineReadyBehindIntro = false

    func togglePlayPause() {
        if isHoldingForIntro { finishIntro(); return }
        // Whatever a hold was doing, it is over: the picture is being stopped
        // or started by hand.
        endSpeedBoost()
        if engine.isPlaying {
            engine.pause()
            phase = .paused
        } else {
            engine.play()
            // Engines routinely come back from a pause at 1×.
            if rate != 1 { engine.setRate(rate) }
            phase = .playing
        }
        updateNowPlaying()
    }

    func play() {
        guard !isHoldingForIntro, !engine.isPlaying else { return }
        engine.play()
        phase = .playing
        updateNowPlaying()
    }

    func pause() {
        guard engine.isPlaying else { return }
        engine.pause()
        phase = .paused
        updateNowPlaying()
    }

    func jump(_ seconds: Double) {
        guard !isHoldingForIntro, isSeekable else { return }
        let target = max(0, min(duration ?? .greatestFiniteMagnitude, currentTime + seconds))
        engine.seek(toSeconds: target)
        // An engine reports the new time on its own schedule; moving the
        // published value now keeps the scrubber from lurching backwards
        // between the tap and the next tick.
        currentTime = target
        updateNowPlaying()
    }

    func seek(toSeconds seconds: Double) {
        guard isSeekable, let duration, duration > 0 else { return }
        engine.seek(toSeconds: max(0, min(duration, seconds)))
        currentTime = seconds
        updateNowPlaying()
    }

    /// The engine can stop dead and still say it is playing, mostly close to
    /// the end of a file after a jump. Left alone the film never finishes, so
    /// Watch Next and the next episode never come. A small seek usually frees
    /// it; when that fails in the last minute, the title is over.
    private func watchForFreeze() {
        guard freezeWatch == nil else { return }
        freezeWatch = Task { [weak self] in
            var lastTime = -1.0
            var stillFor = 0
            var nudgedAt: Double?
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                guard phase == .playing, isSeekable, !isBuffering, !isScrubbing, !isHoldingForIntro,
                      let engine, let duration, duration >= Self.placeholderCeiling else {
                    stillFor = 0
                    continue
                }
                if abs(currentTime - lastTime) > 0.05 {
                    lastTime = currentTime
                    stillFor = 0
                    continue
                }
                stillFor += 2
                guard stillFor >= 8 else { continue }
                stillFor = 0

                let hasBeenNudged = nudgedAt.map { abs(currentTime - $0) < 3 } ?? false
                let remaining = duration - currentTime
                if remaining < 2 || (hasBeenNudged && remaining < 60) {
                    print("[player] frozen \(Int(remaining))s from the end: treating it as finished")
                    engineDidEnd(engine)
                } else if !hasBeenNudged {
                    print("[player] frozen while playing: nudging")
                    let target = min(duration, currentTime + 1)
                    nudgedAt = target
                    engine.seek(toSeconds: target)
                }
            }
        }
    }

    func setRate(_ value: Float) {
        // A speed chosen by hand ends any hold that is still notionally in
        // progress. A press-and-hold whose end SwiftUI never delivered — a
        // click that finishes outside the picture, a gesture cancelled by the
        // menu opening — used to leave the player stuck at "2×" with no way
        // to talk it down, because every later choice was overwritten by a
        // boost that had never ended.
        isBoosting = false
        rate = value
        rateBeforeBoost = value
        engine.setRate(value)
        updateNowPlaying()
    }

    /// Press and hold the picture to run at 2×, as the TV app does; letting go
    /// returns to whatever speed was set before.
    func beginSpeedBoost() {
        guard !isBoosting, isPlaying else { return }
        isBoosting = true
        rateBeforeBoost = rate
        rate = 2
        engine.setRate(2)
    }

    func endSpeedBoost() {
        guard isBoosting else { return }
        isBoosting = false
        rate = rateBeforeBoost
        engine.setRate(rateBeforeBoost)
    }

    /// Nudges a single frame while paused — the `,` and `.` keys, as in
    /// QuickTime. Only the fallback engine can; on the other the picture is
    /// left where it is rather than jolted by a seek pretending to be a step.
    func stepFrame(forward: Bool) {
        guard isSeekable, engine.stepFrame(forward: forward) else { return }
        phase = .paused
    }

    // MARK: Picture

    func setFit(_ value: VideoFit) {
        fit = value
        engine.setFit(value)
    }

    /// "1080p · EAC3": what is actually playing, not what its name claims.
    var details: String {
        guard let engine else { return "" }
        return [engine.pictureSize.flatMap(Self.quality), engine.audioFormat?.uppercased()]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// Judged by width as well as height, since a wide film is stored without
    /// its black bars: 1920 by 800 is a 1080p copy.
    private static func quality(_ size: CGSize) -> String? {
        guard size.width > 0, size.height > 0 else { return nil }
        if size.width >= 3200 || size.height >= 1800 { return "4K" }
        if size.width >= 2300 || size.height >= 1300 { return "1440p" }
        if size.width >= 1700 || size.height >= 1000 { return "1080p" }
        if size.width >= 1100 || size.height >= 700 { return "720p" }
        return "\(Int(size.height))p"
    }

    /// There is another copy of this title to move to.
    var canSwitchSource: Bool { !(alternates.isEmpty && nextTorrents.isEmpty) }

    /// The viewer doesn't like this copy: the next best one takes over from
    /// the same moment. Not held against the source, which did load.
    func switchSource() {
        guard canSwitchSource, hasShownPicture else { return }
        LoadChance.shared.abandon()
        failOver(reason: "the viewer asked for another copy")
    }

    /// The one-key toggle AVPlayer puts behind its zoom glyph.
    func toggleFill() {
        setFit(fit == .fill ? .fit : .fill)
    }

    // MARK: Volume

    func setVolume(_ value: Double) {
        let clamped = max(0, min(1, value))
        volume = clamped
        engine.volume = clamped
        if clamped > 0, isMuted {
            isMuted = false
            engine.isMuted = false
        }
    }

    func nudgeVolume(_ delta: Double) {
        setVolume(volume + delta)
    }

    func toggleMute() {
        isMuted.toggle()
        engine.isMuted = isMuted
    }

    private func readVolume() {
        guard let engine else { return }
        volume = engine.volume
        isMuted = engine.isMuted
    }

    // MARK: Tracks

    func select(_ track: MediaTrack) {
        if audioTracks.contains(where: { $0.trackId == track.trackId }) {
            engine.selectAudioTrack(id: track.trackId)
        } else {
            engine.selectTextTrack(id: track.trackId)
            SubtitleMemory.choice = track.language?.nilWhenEmpty ?? SubtitleMemory.on
        }
        refreshTracks()
    }

    func disableSubtitles() {
        SubtitleMemory.choice = SubtitleMemory.off
        engine.disableSubtitles()
        subtitleCues = []
        refreshTracks()
    }

    /// Loads a subtitle file alongside the stream — an addon's own `.srt`, or
    /// one the viewer points at.
    func addSubtitleFile(_ url: URL) {
        engine.addSubtitleFile(url)
        refreshTracks()
    }

    /// Seconds, positive meaning the subtitles arrive later than the picture.
    func setSubtitleDelay(_ seconds: Double) {
        let value = max(-10, min(10, seconds))
        guard engine.setSubtitleDelay(value) else { return }
        subtitleDelay = value
    }

    func setAudioDelay(_ seconds: Double) {
        let value = max(-10, min(10, seconds))
        guard engine.setAudioDelay(value) else { return }
        audioDelay = value
    }

    func setSubtitleScale(_ scale: Double) {
        let value = max(0.5, min(2.5, scale))
        subtitleScale = value
        SubtitleMemory.scale = value
        // The engine that draws its own cues is told; the one whose cues this
        // app draws is not, because `SubtitleOverlay` reads the same dial.
        _ = engine.setSubtitleScale(value)
    }

    private func refreshTracks() {
        audioTracks = engine.audioTracks
        textTracks = engine.textTracks
    }

    /// Runs once, as soon as the demuxer has read the track list: picks the
    /// audio and subtitles that match the languages the system is set to.
    private func applyTrackPreferenceIfNeeded() {
        guard !hasAppliedTrackPreference else { return }
        let audio = engine.audioTracks
        let text = engine.textTracks
        guard !audio.isEmpty || !text.isEmpty else { return }
        hasAppliedTrackPreference = true

        let choice = TrackPreference.choose(audioTracks: audio, textTracks: text)
        if let track = choice.audio { engine.selectAudioTrack(id: track.trackId) }
        let wanted = SubtitleMemory.apply(to: choice, textTracks: text)
        if let subtitle = wanted {
            engine.selectTextTrack(id: subtitle.trackId)
        } else {
            engine.disableSubtitles()
        }

        if choice.subtitlesForcedByLanguage, let name = choice.subtitle?.trackName {
            show(notice: "No audio in your language — subtitles on (\(name))")
        }

        refreshTracks()
    }

    // MARK: Resume

    /// Where playback should pick up, or nil to start at the top.
    ///
    /// A failover's own position wins: it is exact, and it exists even in the
    /// first half-minute, where the stored resume point does not. The floor
    /// keeps a resume point of a few seconds from being worth an option.
    private func pendingResumeTarget() -> Double? {
        if let handover = pendingResume, handover > 1 {
            // Deliberately silent. The viewer did not ask for a different
            // source and does not need telling that one was swapped in — and
            // an engine swap is the same: it is the same film, still playing.
            announcesResume = false
            return handover
        }
        guard let request, !request.startsFromBeginning,
              let stored = PlaybackProgress.position(for: request.resumeKey),
              stored > Self.minimumResumeSeconds else { return nil }
        announcesResume = true
        return stored
    }

    /// Whether the position being resumed to is one worth mentioning — a
    /// stored resume point is, a failover's handover is not.
    private var announcesResume = false

    /// Anything shorter than this is a placeholder, not a title.
    static let placeholderCeiling: Double = 60

    /// Below this, starting from the top is faster and no less correct.
    private static let minimumResumeSeconds: Double = 5

    /// The position the open was asked to begin at, until a picture confirms it.
    private var announceResumeWhenPlaying: Double?

    /// Confirms the opening actually began where it was asked to.
    ///
    /// A start position is honoured by every container this app opens in
    /// practice, but it is a request rather than a guarantee — a stream whose
    /// server refuses ranged reads starts at zero regardless. Rather than trust
    /// it blindly, the position is checked once the picture exists and seeked
    /// the old way only if it didn't take.
    private func confirmResumeLanded() {
        guard let target = announceResumeWhenPlaying else { return }
        announceResumeWhenPlaying = nil

        if engine.currentTime < target - 10 {
            didSeekToResumePoint = false
            pendingResume = target
            seekToResumePointIfNeeded()
            return
        }
        announceResume(at: target)
    }

    /// The viewer is told where they were picked up from — but only for a
    /// stored resume point, never for a failover, which is meant to pass
    /// unremarked.
    private func announceResume(at seconds: Double) {
        guard announcesResume else { return }
        announcesResume = false
        show(notice: "Resumed from \(Self.timecode(seconds))")
    }

    private func seekToResumePointIfNeeded() {
        guard !didSeekToResumePoint, let request, let duration, duration > 0 else { return }
        didSeekToResumePoint = true

        // A failover's own position wins: it is exact, and it exists even in
        // the first half-minute, where the stored resume point does not.
        if let handover = pendingResume {
            pendingResume = nil
            guard handover < duration else { return }
            seek(toSeconds: handover)
            return
        }

        guard !request.startsFromBeginning,
              let resume = PlaybackProgress.position(for: request.resumeKey), resume < duration else { return }
        seek(toSeconds: resume)
        announceResume(at: resume)
    }

    func startOver() {
        seek(toSeconds: 0)
        notice = nil
    }

    private func recordProgress(final: Bool = false) {
        // A clip this short is a host's "not cached yet" placeholder, never
        // the title itself; recording it would mark the film as finished.
        guard let request, let duration, duration >= Self.placeholderCeiling else { return }
        let seconds = countsAsFinished ? duration : currentTime
        PlaybackProgress.record(key: request.resumeKey, seconds: seconds, duration: duration)
        // The title page is still underneath, showing where things stood before.
        if final { NotificationCenter.default.post(name: PlayerExit.saved, object: nil) }

        // And outward, so the Continue Watching shelf — here and on every other
        // device on this account — knows what this one just watched. Throttled
        // inside the sync; the write on the way out is not.
        let key = request.resumeKey
        Task {
            await WatchProgressSync.shared.record(
                resumeKey: key,
                seconds: seconds,
                duration: duration,
                force: final
            )
        }
    }

    private func show(notice text: String) {
        notice = text
        noticeDismissal?.cancel()
        noticeDismissal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    // MARK: System integration

    /// Without an explicit playback session the app stays on the ambient
    /// category, which mutes behind the ring switch and stops at lock.
    private func configureAudioSession() {
        // macOS has no AVAudioSession: routing and mixing are the system's
        // business there, and an app that plays audio needs no set-up.
        #if !os(macOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
        #endif
    }

    /// The lock screen, Control Centre, AirPods stems and the TV remote all
    /// speak through the remote command centre.
    private func configureRemoteCommands() {
        let centre = MPRemoteCommandCenter.shared()

        centre.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.play() }
            return .success
        }
        centre.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        centre.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        centre.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skipInterval)]
        centre.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.jump(Self.skipInterval) }
            return .success
        }
        centre.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skipInterval)]
        centre.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.jump(-Self.skipInterval) }
            return .success
        }
        centre.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(toSeconds: event.positionTime) }
            return .success
        }
        // Control Centre's speed control, and the same rates the speed menu
        // offers, so the two never disagree.
        centre.changePlaybackRateCommand.supportedPlaybackRates = Self.rates.map { NSNumber(value: $0) }
        centre.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.setRate(event.playbackRate) }
            return .success
        }
        // The track buttons skip, the same distance as the on-screen buttons.
        centre.nextTrackCommand.isEnabled = true
        centre.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.jump(Self.skipInterval) }
            return .success
        }
        centre.previousTrackCommand.isEnabled = true
        centre.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.jump(-Self.skipInterval) }
            return .success
        }
    }

    private func updateNowPlaying() {
        guard let request else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: request.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyIsLiveStream: duration == nil,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
        ]
        if let subtitle = request.subtitle {
            info[MPMediaItemPropertyArtist] = subtitle
        }
        if let duration {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    static func timecode(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let (hours, minutes, secs) = (total / 3600, (total % 3600) / 60, total % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }
}

// MARK: - Engine callbacks

/// Both engines report the same seven things, in the screen's own vocabulary;
/// which one is speaking only matters in one place below, where a failure
/// decides between the other engine and the next source.
extension NuvioPlayerModel: PlaybackEngineDelegate {
    func engineDidBeginOpening(_ engine: PlaybackEngine) {
        guard isCurrent(engine) else { return }
        engineReadyBehindIntro = false
        if phase != .opening { phase = .opening }
    }

    func engineDidStartPlaying(_ engine: PlaybackEngine) {
        guard isCurrent(engine) else { return }
        // The source produced a picture, so its turn is over and it has earned
        // its place; nothing pulls it out from here — not the watchdog, and not
        // the other engine.
        openWatchdog?.cancel()
        hasTriedFallbackForCurrentSource = true
        // Loaded, so this is the moment for the intro: it plays over the
        // waiting film, which then starts with nothing left to load.
        if wantsIntro {
            engine.pause()
            engineReadyBehindIntro = true
            if !isHoldingForIntro {
                LoadChance.shared.pictureStarted(url: currentAddress)
                isHoldingForIntro = true
            }
            return
        }
        phase = .playing
        bufferingDelay?.cancel()
        bufferingDelay = nil
        isBuffering = false
        isSeekable = engine.isSeekable
        if playingSince == nil { playingSince = Date() }
        LoadChance.shared.pictureStarted(url: currentAddress)
        if !hasShownPicture { hasShownPicture = true }
        watchForFreeze()
        // An engine opens every source at 1×, so a speed set before this one
        // started — or carried over from the source it replaced — has to be
        // put back or the label and the picture disagree.
        if rate != 1 { engine.setRate(rate) }
        confirmResumeLanded()
        applyTrackPreferenceIfNeeded()
        readVolume()
        updateNowPlaying()
    }

    func engineDidPause(_ engine: PlaybackEngine) {
        guard isCurrent(engine), !isHoldingForIntro else { return }
        phase = .paused
        updateNowPlaying()
    }

    func engineDidEnd(_ engine: PlaybackEngine) {
        guard isCurrent(engine) else { return }
        // A debrid host answers an uncached file with a few seconds of "try
        // again soon" video. It opens and plays like a real source, so the
        // auto-pick takes it — and its end is not the film's end. Treat it as
        // a dead source: next one, from the real resume point.
        if let duration, duration > 0, duration < Self.placeholderCeiling {
            pendingResume = request.flatMap { PlaybackProgress.position(for: $0.resumeKey) }
            if failOver(reason: "placeholder clip (\(Int(duration))s)") { return }
            phase = .failed("This source isn't ready on its host yet. Try another one.")
            return
        }
        phase = .ended
        updateNowPlaying()
    }

    func engine(_ engine: PlaybackEngine, didFailWith reason: String) {
        guard isCurrent(engine), phase != .ended else { return }
        // The order matters: this source, on the other engine, before the next
        // source on this one. The viewer chose this source.
        if fallBackToOtherEngine(reason: reason) { return }
        if failOver(reason: reason) { return }
        exhausted(
            phase == .opening
                ? "This stream couldn't be opened. The source may be offline, or it refused the request."
                : "This stream ended early. The source stopped sending data."
        )
    }

    func engine(_ engine: PlaybackEngine, isBuffering buffering: Bool) {
        guard isCurrent(engine) else { return }
        bufferingDelay?.cancel()
        bufferingDelay = nil
        guard buffering else {
            isBuffering = false
            return
        }
        // Once the picture is moving, the engine reports small top-ups all the
        // time. Only a stall that lasts is worth putting a card over the video.
        // The same goes for a jump made while paused.
        guard phase != .opening else {
            isBuffering = true
            return
        }
        bufferingDelay = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            self?.isBuffering = true
        }
    }

    func engineDidUpdate(_ engine: PlaybackEngine) {
        PlayerMetrics.measure("engineUpdate") { handleUpdate(engine) }
    }

    private func handleUpdate(_ engine: PlaybackEngine) {
        guard isCurrent(engine) else { return }

        if duration == nil, let length = engine.duration {
            // A debrid service that hasn't cached the file answers with a
            // short "downloading to provider" clip instead of the film. A
            // movie under two minutes is that placeholder: try the next source.
            if request?.isFeature == true, length > 0, length < 120,
               failOver(reason: "placeholder clip (\(Int(length))s)") {
                return
            }
            duration = length
            seekToResumePointIfNeeded()
        }
        // Read every update, not once at the start: seekability is something
        // the demuxer works out, and it is routinely false for the first
        // moment of a perfectly ordinary file.
        if isSeekable != engine.isSeekable { isSeekable = engine.isSeekable }
        // Tracks can appear a little after playback starts on a stream whose
        // headers arrive late.
        applyTrackPreferenceIfNeeded()

        // Cues turn over several times a second on a busy subtitle track, and
        // the overlay is the only thing that reads them, so they are published
        // on every tick rather than once a second like the rest.
        let cues = engine.hostSubtitleCues
        if cues.count != subtitleCues.count || cues.map(\.id) != subtitleCues.map(\.id) {
            subtitleCues = cues
        }

        guard !isScrubbing else { return }
        // Until a resumed open shows its first picture the engine's clock still
        // reads zero. Taking it would put the transport bar back at the start
        // and, worse, record zero as the resume point.
        if let target = announceResumeWhenPlaying, engine.currentTime < target - 10 { return }
        currentTime = engine.currentTime

        // Everything below is per-second work. `% 5` on its own was true for
        // every tick inside that second, so the resume point was rewritten
        // several times over rather than once — and each write re-encodes the
        // whole store.
        let second = Int(currentTime)
        guard second != lastTickSecond else { return }
        lastTickSecond = second

        updateNowPlaying()

        // Cheap enough to keep the resume point close to the truth without a
        // timer of its own.
        if second % 5 == 0 { recordProgress() }
    }

    /// A torn-down engine can still have a callback in flight — both of them
    /// hop to the main actor to report — and a dead engine must not be allowed
    /// to fail the source that replaced it.
    private func isCurrent(_ candidate: PlaybackEngine) -> Bool {
        engine === candidate
    }
}

// MARK: - Video surface

/// A bare view for the running engine to draw into. Both add their output as a
/// subview of it — libvlc its own render surface, the player engine its
/// `AetherPlayerView` — which is also what lets the two be swapped underneath a
/// picture that is already on screen.
///
/// That subview is created once, at the size the host happened to be when
/// playback opened, and libvlc does not resize it afterwards. On a phone the
/// host never changes size, so nothing showed; in a Mac window — resized,
/// zoomed, taken full screen — the picture stayed the size the window was when
/// the stream started, sitting in a corner of a black frame. The host below
/// therefore re-frames whatever libvlc puts inside it on every layout pass, so
/// the picture always fills the window and `videoFitMode` can letterbox it.
#if os(macOS)
final class VideoHostView: NSView {
    override func layout() {
        super.layout()
        // libvlc draws into that subview through an OpenGL framebuffer, so the
        // frame handed to it is the size of the render surface. A zero or
        // sub-pixel frame leaves the framebuffer incomplete, and the next
        // frame libvlc prepares dies on its own assert, on the vout thread:
        //
        //   Assertion failed: (!"GL_INVALID_FRAMEBUFFER_OPERATION"),
        //   function vout_display_opengl_Prepare, file vout_helper.c
        //
        // AppKit lays a view out at zero more often than it looks: before the
        // first real pass, while a window is live-resized, and across the
        // full-screen transition. The picture is simply left at its last good
        // size until there is a real one to give it.
        guard bounds.width >= 1, bounds.height >= 1 else { return }
        for subview in subviews where subview.frame != bounds {
            subview.frame = bounds
        }
    }
}

private struct VideoSurface: NSViewRepresentable {
    let model: NuvioPlayerModel
    let request: PlaybackRequest

    func makeNSView(context: Context) -> NSView {
        let view = VideoHostView()
        // NSView draws nothing of its own, so the black behind the picture has
        // to come from a backing layer rather than a `backgroundColor`.
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        // Opened here rather than in `onAppear`: libvlc needs the view it
        // will draw into, and this is the first moment it exists.
        Task { @MainActor in model.open(request, into: view) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        view.needsLayout = true
    }
}
#else
final class VideoHostView: UIView {
    override func layoutSubviews() {
        super.layoutSubviews()
        // The same guard as the AppKit host above: a zero-sized frame handed
        // to libvlc's GL surface takes the vout thread down with an assert,
        // and iOS on a Mac resizes this view as freely as AppKit does.
        guard bounds.width >= 1, bounds.height >= 1 else { return }
        for subview in subviews where subview.frame != bounds {
            subview.frame = bounds
        }
    }
}

private struct VideoSurface: UIViewRepresentable {
    let model: NuvioPlayerModel
    let request: PlaybackRequest

    func makeUIView(context: Context) -> UIView {
        let view = VideoHostView()
        view.backgroundColor = .black
        // Opened here rather than in `onAppear`: libvlc needs the view it
        // will draw into, and this is the first moment it exists.
        Task { @MainActor in model.open(request, into: view) }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        view.setNeedsLayout()
    }
}
#endif

// MARK: - The screen

/// Every stream in the app opens here.
struct NuvioPlayerScreen: View {
    let request: PlaybackRequest

    @Environment(\.dismiss) private var dismiss
    /// Set when the player is presented as a full-window cover rather than as
    /// a sheet, because `dismiss` has nothing to dismiss in that case.
    @Environment(\.platformCoverDismiss) private var coverDismiss
    @StateObject private var model = NuvioPlayerModel()
    @State private var chromeVisible = true
    #if os(macOS)
    /// Mirrors the window so the full-screen glyph flips however it was entered.
    @State private var isFullScreen = MacFullScreen.isActive
    #endif
    @State private var hideTask: Task<Void, Never>?
    /// The position the thumb is being dragged to, before it is committed.
    @State private var scrubTarget: Double?
    /// The running total of a burst of skips, so repeated taps read "+30s"
    /// rather than three separate "+10s" — as AVKit's own skip badge does.
    @State private var skipTotal: Double = 0
    @State private var skipReset: Task<Void, Never>?
    @State private var volumeExpanded = false
    #if os(iOS) || os(macOS)
    /// The picture is being pressed and held. SwiftUI clears this itself when
    /// the gesture ends or is cancelled, so a hold can't outlive the press.
    @GestureState private var isHoldingPicture = false
    #endif
    /// The size of the player itself, not of the display. On a Mac the player
    /// fills a window that is rarely the size of the screen, and the skip
    /// gesture needs to know which half of *that* was tapped.
    @State private var size: CGSize = .zero
    /// Seconds left on the next-episode card; nil while it is not showing.
    @State private var nextCountdown: Int?
    @State private var countdownTask: Task<Void, Never>?
    @FocusState private var nextFocused: Bool
    @FocusState private var skipFocused: Bool
    /// What to offer after a film, found while it plays.
    @State private var watchNext: [MetaItem] = []
    @State private var showsWatchNext = false
    #if os(tvOS)
    @Namespace private var playerFocus
    private enum TVFocus: Hashable { case play, scrubber, wake }
    @FocusState private var tvFocus: TVFocus?
    /// Presses in a row on the time bar, which is what makes each step longer.
    @State private var scrubRun = 0
    @State private var lastScrubPress = Date.distantPast
    @State private var lastScrubForward = true
    #endif

    var body: some View {
        let _ = PlayerMetrics.count("screenBody")
        ZStack {
            Color.black.ignoresSafeArea()

            VideoSurface(model: model, request: request)
                .ignoresSafeArea()

            // Drawn here rather than by the engine: the player engine hands its
            // frames to the platform so Dolby Vision and Atmos survive, and
            // nothing burns cues into the picture on that path. Empty while the
            // libvlc fallback is playing, which draws its own.
            SubtitleOverlay(cues: model.subtitleCues, scale: model.subtitleScale)
                .ignoresSafeArea()

            #if os(iOS) || os(macOS)
            // One tap on the picture brings the controls up, the next puts them
            // away — YouTube's rule, and every phone player's. Waiting out the
            // four-second timer to see the frame again is exactly what this
            // replaces: check the time, change a track, tap, carry on.
            //
            // It is its own layer rather than another gesture on the root
            // because the root already carries the scrub drag and the
            // press-and-hold boost, and a tap that has to win against those two
            // is a tap that only sometimes lands. The controls are drawn above
            // this, so a tap on a button belongs to the button and a tap
            // anywhere else belongs to the toggle.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { location in
                    #if os(macOS)
                    // On a Mac a double-click on the picture is full screen,
                    // the way QuickTime and every browser player answer it.
                    _ = location
                    MacFullScreen.toggle()
                    revealChrome()
                    return
                    #endif
                    // Double-tap either half to skip, the way every phone
                    // player does. Declared before the single tap so the two
                    // resolve against each other here rather than across
                    // separate modifiers.
                    let width = size.width > 0 ? size.width : PlatformScreen.width
                    let forward = location.x > width / 2
                    skip(by: forward ? NuvioPlayerModel.skipInterval : -NuvioPlayerModel.skipInterval)
                }
                .onTapGesture { toggleChrome() }
                .ignoresSafeArea()
            #endif

            if showsWatchNext {
                WatchNextScreen(
                    items: watchNext, addonBaseURL: request.addonBaseURL,
                    startsMuted: model.isMuted, open: openWatchNext, close: { close() }
                )
                .transition(.opacity)
            } else if let seconds = nextCountdown, let label = request.nextEpisode {
                nextEpisodeCard(label, seconds: seconds)
            } else if case .failed(let message) = model.phase {
                failure(message)
            } else {
                if model.isHoldingForIntro {
                    NuviOSIntro { model.finishIntro() }
                } else if showsCinemaLoading {
                    CinemaLoadingScreen(
                        title: request.title, subtitle: request.subtitle,
                        artwork: request.artwork, logo: request.logo,
                        action: { close() }
                    )
                    .transition(.opacity)
                } else if model.phase == .opening || model.isBuffering {
                    openingIndicator
                }

                if skipTotal != 0 {
                    skipBadge
                }

                if model.isBoosting {
                    boostBadge
                }

                if chromeVisible, !showsCinemaLoading, !model.isHoldingForIntro {
                    chrome.transition(.opacity)
                }
                #if os(tvOS)
                // The skip button takes focus instead while it is up, so one
                // click skips; any swipe still brings the controls back.
                if !chromeVisible, !showsCinemaLoading, !model.isHoldingForIntro, model.activeSkip == nil, !model.offersNextEpisode {
                    // With the chrome away nothing on screen could take focus,
                    // and a screen with nothing focused gets no remote input at
                    // all — so the controls could never be brought back. This
                    // holds focus while they are hidden: a click brings them up,
                    // and swipes reach the move handler on the root.
                    Button { revealChrome(); focusPlay() } label: {
                        Color.clear
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(HiddenChromeWakeStyle())
                    .focused($tvFocus, equals: .wake)
                    .ignoresSafeArea()
                    // Claimed, not left to the focus engine: when the view
                    // that had focus (the intro, the controls) is removed, it
                    // can settle on nothing and the remote goes dead.
                    .onAppear { claimFocus() }
                }
                #endif

                if let segment = model.activeSkip {
                    skipSegmentButton(segment.kind.label) { model.skip(segment) }
                } else if model.offersNextEpisode {
                    skipSegmentButton(SkipSegment.Kind.credits.label) {
                        model.markFinished()
                        playNext(byViewer: true)
                    }
                }

                if let notice = model.notice {
                    noticeBanner(notice)
                }
            }

            #if os(iOS) || os(macOS)
            if !showsWatchNext { keyboardShortcuts }
            #endif
        }
        // Always as large as whatever is presenting it — the whole window on a
        // Mac, the whole screen on a phone or a TV.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in isFullScreen = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in isFullScreen = false }
        #endif
        .preferredColorScheme(.dark)
        #if os(iOS)
        // Status bar and home indicator are phone chrome; a Mac has neither.
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        #endif
        #if os(iOS) || os(macOS)
        .contentShape(Rectangle())
        .gesture(scrubGesture)
        .simultaneousGesture(boostGesture)
        .onChange(of: isHoldingPicture) { _, holding in
            if !holding {
                model.endSpeedBoost()
            } else if !model.isScrubbing, !showsWatchNext {
                model.beginSpeedBoost()
            }
        }
        // A pointer is the Mac's idea of activity: the controls come back when
        // the mouse moves and retreat again when it settles, exactly as they
        // do over an AVPlayer view.
        .onContinuousHover { phase in
            switch phase {
            case .active: revealChrome()
            case .ended: break
            }
        }
        #else
        .onChange(of: model.isHoldingForIntro) { _, holding in
            if !holding { claimFocus() }
        }
        .onPlayPauseCommand {
            // Mid-scrub, play/pause means "go there", as on the system player.
            PlayerExit.autoAdvances = 0
            if showsWatchNext { return }
            if nextCountdown != nil { playNext(byViewer: true) }
            else if scrubTarget != nil { commitTVScrub() } else { model.togglePlayPause() }
        }
        .onExitCommand {
            // Back peels one layer at a time: a scrub preview, then the
            // controls, and only a bare picture closes the film.
            PlayerExit.autoAdvances = 0
            if showsWatchNext || nextCountdown != nil || showsCinemaLoading {
                close()
            } else if scrubTarget != nil {
                scrubTarget = nil
                model.isScrubbing = false
                tvFocus = .play
            } else if chromeVisible {
                hideTask?.cancel()
                withAnimation(.easeInOut(duration: 0.25)) { chromeVisible = false }
            } else {
                close()
            }
        }
        .onMoveCommand { direction in
            // With the controls up, left and right move between buttons; only
            // a bare picture treats them as a skip.
            PlayerExit.autoAdvances = 0
            guard !chromeVisible, nextCountdown == nil, !showsWatchNext else { return }
            switch direction {
            case .left: skip(by: -NuvioPlayerModel.skipInterval)
            case .right: skip(by: NuvioPlayerModel.skipInterval)
            default: break
            }
            revealChrome()
            if direction == .up { focusPlay() }
        }
        #endif
        .task {
            guard request.isFeature, request.pageID != nil, PostPlaySetting.isEnabled else { return }
            // Well clear of the opening, which needs the connection more.
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            watchNext = await WatchNext.titles(for: request)
            // Looked up now, so the first trailer starts without a wait.
            for item in watchNext {
                await TrailerioClient.shared.warm(
                    imdbID: item.id, type: item.type, bases: TmdbSettings.shared.trailerBases)
            }
        }
        .onAppear {
            scheduleHide()
            #if os(iOS)
            // A stream is a landscape thing: the screen turns on the way in,
            // whichever way the phone is being held, and is handed back on
            // the way out. A Mac window has no orientation to lock.
            PlayerOrientation.lockLandscape()
            #endif
        }
        .onDisappear {
            hideTask?.cancel()
            skipReset?.cancel()
            countdownTask?.cancel()
            model.stop()
            #if os(iOS)
            PlayerOrientation.release()
            #endif
        }
        .onChange(of: model.phase) { _, phase in
            // The chrome should be up whenever there is a decision to make.
            switch phase {
            case .paused, .ended, .failed: revealChrome(autoHide: false)
            case .playing: scheduleHide()
            case .opening: break
            }
            if phase == .ended {
                if request.nextEpisode != nil {
                    offerNextEpisode()
                } else if !watchNext.isEmpty {
                    hideTask?.cancel()
                    // The film is over: let go of the sound and the stream
                    // before the trailers start.
                    model.stop()
                    withAnimation(.easeInOut(duration: 0.5)) { showsWatchNext = true }
                } else {
                    close()
                }
            }
        }
    }

    // MARK: Watch next

    private func openWatchNext(_ item: MetaItem) {
        guard let pageID = request.pageID else { return }
        let choice = WatchNextChoice(
            pageID: pageID,
            selection: MetaSelection(item: item, addonBaseURL: request.addonBaseURL, related: watchNext)
        )
        close()
        // The page can only push once everything over it has gone: on a phone
        // or a TV that is the player and then the picker.
        #if os(macOS)
        let delay = 0.3
        #else
        let delay = 1.2
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            NotificationCenter.default.post(name: WatchNextChoice.picked, object: choice)
        }
    }

    // MARK: Next episode

    /// After this many episodes with nobody touching the remote, ask first.
    private static let unattendedLimit = 3

    private var isAskingStillWatching: Bool { PlayerExit.autoAdvances >= Self.unattendedLimit }

    private func offerNextEpisode() {
        hideTask?.cancel()
        chromeVisible = false
        nextCountdown = 10
        nextFocused = true
        countdownTask?.cancel()
        guard !isAskingStillWatching else { return }
        countdownTask = Task { @MainActor in
            while let left = nextCountdown, left > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                nextCountdown = left - 1
            }
            playNext(byViewer: false)
        }
    }

    private func playNext(byViewer: Bool) {
        countdownTask?.cancel()
        PlayerExit.autoAdvances = byViewer ? 0 : PlayerExit.autoAdvances + 1
        #if os(macOS)
        let next = request.nextEpisodeID
        // Another episode is coming, so a full-screen window stays that way.
        close(leavingFullScreen: false)
        // After the player has left the window, or the sheet opens beneath it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NotificationCenter.default.post(name: PlayerExit.playNext, object: next)
        }
        #else
        PlayerExit.wantsNext = true
        close()
        #endif
    }

    private func nextEpisodeCard(_ label: String, seconds: Int) -> some View {
        VStack(spacing: 24) {
            Text(isAskingStillWatching ? "Still watching?" : "Next episode in \(seconds)")
                .font(.title2.weight(.bold).monospacedDigit())
            Text(label)
                .font(.headline)
                .foregroundStyle(.white.opacity(0.75))
            HStack(spacing: 30) {
                Button("Play now") { playNext(byViewer: true) }
                    .focused($nextFocused)
                Button("Stop") {
                    PlayerExit.autoAdvances = 0
                    close()
                }
            }
            .buttonStyle(.glass)
        }
        .foregroundStyle(.white)
        .padding(48)
        .glassEffect(PlayerChrome.reading, in: .rect(cornerRadius: 28))
        .onAppear { nextFocused = true }
    }

    // MARK: States

    /// The full loading screen, until this film's first picture.
    private var showsCinemaLoading: Bool {
        request.usesCinemaLoading && !model.hasShownPicture && model.phase == .opening
    }

    private var openingIndicator: some View {
        VStack(spacing: 12) {
            Text(model.phase == .opening ? "Starting…" : "Loading…")
                .font(.callout.weight(.medium))
                .foregroundStyle(.white.opacity(0.9))
            // A torrent says how it is getting on, so a slow start is not a mystery.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if let buffered = TorrentPlayback.shared.buffered {
                    ProgressView(value: min(max(buffered, 0), 1))
                        .progressViewStyle(.linear)
                        .tint(.white)
                        .frame(width: 200)
                } else {
                    ProgressView()
                        .controlSize(.regular)
                        .tint(.white)
                }
            }
            if model.phase == .opening, let chance = model.loadChance {
                Text("\(chance)% chance of loading")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 20)
        .glassEffect(PlayerChrome.reading, in: .rect(cornerRadius: 22))
        .glassEffectTransition(.materialize)
    }

    /// "Skip Intro" or "Next Episode", bottom right, above the controls when
    /// they are up.
    private func skipSegmentButton(_ label: String, action: @escaping () -> Void) -> some View {
        VStack {
            Spacer(minLength: 0)
            HStack {
                Spacer(minLength: 0)
                Button {
                    action()
                    scheduleHide()
                } label: {
                    SkipSegmentLabel(text: label, unit: unit)
                }
                .playerButtonStyle()
                .focused($skipFocused)
            }
            #if os(tvOS)
            // The full width, so pressing up from any control reaches it.
            .focusSection()
            #endif
        }
        .padding(.horizontal, sideInset)
        .padding(.bottom, chromeVisible ? PlayerChrome.noticeLiftedInset : PlayerChrome.bottomInset)
        .onAppear { if !chromeVisible { skipFocused = true } }
        .onChange(of: chromeVisible) { _, visible in if !visible { skipFocused = true } }
        .transition(.opacity)
    }

    private var skipBadge: some View {
        HStack(spacing: 8) {
            Image(systemName: skipTotal > 0 ? "goforward" : "gobackward")
            Text("\(skipTotal > 0 ? "+" : "−")\(Int(abs(skipTotal)))s")
        }
        .font(.title3.weight(.semibold).monospacedDigit())
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .glassEffect(PlayerChrome.overMedia, in: .capsule)
        .glassEffectTransition(.materialize)
        .foregroundStyle(.white)
        .transition(.opacity)
    }

    private var boostBadge: some View {
        VStack {
            HStack(spacing: 6) {
                Text("2×").fontWeight(.bold)
                Image(systemName: "forward.fill")
            }
            .font(PlayerChrome.captionFont)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .glassEffect(PlayerChrome.overMedia, in: .capsule)
            .glassEffectTransition(.materialize)
            .foregroundStyle(.white)
            .padding(.top, PlayerChrome.topInset + 4)
            Spacer()
        }
        .transition(.opacity)
    }

    private func failure(_ message: String) -> some View {
        VStack(spacing: 18) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundStyle(.white.opacity(0.55))

            Text(message)
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white.opacity(0.8))
                .frame(maxWidth: 420)

            HStack(spacing: 14) {
                Button("Try again") { model.retry() }
                    .buttonStyle(.glassProminent)
                Button("Back to sources") {
                    PlayerExit.wantsSources = true
                    close()
                }
                    .buttonStyle(.glass)
            }
            .font(.headline)
        }
        .padding(34)
        .glassEffect(PlayerChrome.reading, in: .rect(cornerRadius: 28))
    }

    private func noticeBanner(_ text: String) -> some View {
        VStack {
            Spacer()
            HStack(spacing: 14) {
                Text(text)
                    .font(PlayerChrome.captionFont.weight(.medium))
                Button("Start over") { model.startOver() }
                    .font(PlayerChrome.captionFont.weight(.semibold))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .glassEffect(PlayerChrome.overMedia, in: .capsule)
            .foregroundStyle(.white)
            .padding(.bottom, chromeVisible ? PlayerChrome.noticeLiftedInset : 40)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    // MARK: Chrome

    /// How wide a control is. Everything in the chrome is drawn in proportion
    /// to this, so a bigger window gets the same layout, only larger.
    private var unit: CGFloat {
        #if os(tvOS)
        64
        #elseif os(macOS)
        min(max(size.width / 31, 38), 62)
        #else
        min(max(size.width / 20, 38), 50)
        #endif
    }

    private var sideInset: CGFloat {
        #if os(tvOS)
        60
        #elseif os(macOS)
        size.width * 0.055
        #else
        20
        #endif
    }

    /// Laid out the way Apple's TV app is: close and sound along the top, and
    /// along the bottom the title, the transport, the tracks and the time bar.
    /// The middle of the picture stays clear.
    private var chrome: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.45), location: 0),
                    .init(color: .clear, location: 0.22),
                    .init(color: .clear, location: 0.55),
                    .init(color: .black.opacity(0.7), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // One container, so the pieces are lit and sampled together and
            // flow into each other as they grow, like the volume bar.
            GlassEffectContainer(spacing: unit * 0.25) {
                VStack(spacing: 0) {
                    topBar
                    Spacer(minLength: 0)
                    controlRow
                        .padding(.bottom, unit * 0.4)
                    timeRow
                }
            }
            .padding(.horizontal, sideInset)
            .padding(.top, PlayerChrome.topInset)
            .padding(.bottom, PlayerChrome.bottomInset)
        }
        .foregroundStyle(.white)
    }

    private var topBar: some View {
        HStack(spacing: 0) {
            GlassGroup {
                RoundIcon("xmark", label: "Close", diameter: unit) { close() }
                #if os(macOS)
                RoundIcon(
                    isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    label: isFullScreen ? "Exit Full Screen" : "Enter Full Screen",
                    diameter: unit
                ) { MacFullScreen.toggle() }
                #endif
            }

            Spacer(minLength: 0)

            #if os(iOS) || os(macOS)
            GlassGroup { volumeControl }
            #endif
        }
    }

    /// The title, the transport in the middle, and the tracks. The two sides
    /// share the width evenly, so the transport is always centred.
    private var controlRow: some View {
        HStack(alignment: .bottom, spacing: unit * 0.5) {
            VStack(alignment: .leading, spacing: unit * 0.06) {
                Text(request.title)
                    .font(.system(size: unit * 0.5, weight: .bold))
                titleDetail
                    .font(.system(size: unit * 0.31, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .lineLimit(1)
            .shadow(color: .black.opacity(0.4), radius: 6, y: 1)
            .frame(maxWidth: .infinity, alignment: .leading)

            transport

            GlassGroup {
                SteadyMenu(key: "\(unit) \(model.audioTracks)") { audioMenu }.equatable()
                SteadyMenu(key: "\(unit) \(model.textTracks)") { subtitleMenu }.equatable()
                SteadyMenu(key: moreMenuKey) { moreMenu }.equatable()
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        #if os(tvOS)
        .focusSection()
        .focusScope(playerFocus)
        #endif
    }

    /// The episode, and when it will be over.
    private var titleDetail: some View {
        HStack(spacing: 0) {
            if let subtitle = request.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                if canSeek { Text(" · ") }
            }
            if canSeek, let duration = model.duration {
                endsAtLabel(remaining: max(0, duration - (scrubTarget ?? model.currentTime)))
                    .layoutPriority(1)
            }
        }
    }

    private var canSeek: Bool {
        model.isSeekable && !model.isLiveChannel && (model.duration ?? 0) > 0
    }

    private var transport: some View {
        HStack(spacing: unit * 0.4) {
            if canSeek {
                RoundIcon("gobackward.10", label: "Back 10 seconds", diameter: unit) {
                    skip(by: -NuvioPlayerModel.skipInterval)
                }
                .glassEffect(PlayerChrome.control, in: .circle)
            }

            RoundIcon(
                model.isPlaying ? "pause.fill" : "play.fill",
                label: model.isPlaying ? "Pause" : "Play",
                diameter: unit * 1.4
            ) {
                model.togglePlayPause()
                scheduleHide()
            }
            #if os(tvOS)
            .prefersDefaultFocus(true, in: playerFocus)
            .focused($tvFocus, equals: .play)
            #endif
            .glassEffect(PlayerChrome.control, in: .circle)

            if canSeek {
                RoundIcon("goforward.10", label: "Forward 10 seconds", diameter: unit) {
                    skip(by: NuvioPlayerModel.skipInterval)
                }
                .glassEffect(PlayerChrome.control, in: .circle)
            }
        }
    }

    /// Time so far, the bar, and what is left.
    @ViewBuilder
    private var timeRow: some View {
        let position = scrubTarget ?? model.currentTime

        HStack(spacing: unit * 0.35) {
            if model.isLiveChannel || model.isLive {
                Circle().fill(.red).frame(width: unit * 0.16, height: unit * 0.16)
                Text("LIVE").fontWeight(.bold)
                Spacer(minLength: 0)
            } else if let duration = model.duration, canSeek {
                Text(NuvioPlayerModel.timecode(position))
                #if os(tvOS)
                tvScrubber(position: position, duration: duration)
                #else
                timeBar(position: position, duration: duration)
                #endif
                Text("-" + NuvioPlayerModel.timecode(max(0, duration - position)))
            } else {
                // The stream hasn't said how long it is yet.
                Text(NuvioPlayerModel.timecode(position))
                Capsule()
                    .fill(.white.opacity(0.25))
                    .frame(height: unit * 0.14)
            }
        }
        .font(.system(size: unit * 0.31, weight: .medium).monospacedDigit())
        .foregroundStyle(.white.opacity(0.85))
        .shadow(color: .black.opacity(0.4), radius: 4, y: 1)
    }

    private func timeBar(position: Double, duration: Double) -> some View {
        TimeBar(
            position: min(position, duration),
            duration: duration,
            isScrubbing: scrubTarget != nil || model.isScrubbing || scrubberFocused,
            unit: unit,
            onScrub: { target in
                model.isScrubbing = true
                scrubTarget = target
                revealChrome(autoHide: false)
            },
            onCommit: { target in
                model.seek(toSeconds: target)
                scrubTarget = nil
                model.isScrubbing = false
                scheduleHide()
            }
        )
    }

    /// "Ends 10:42 PM", ticking with the clock and allowing for the rate.
    private func endsAtLabel(remaining: Double) -> some View {
        TimelineView(.everyMinute) { context in
            let rate = model.rate > 0 ? Double(model.rate) : 1
            let end = context.date.addingTimeInterval(remaining / rate)
            Text("\(rate == 1 ? "" : "\(String(format: "%g", rate))× · ")Ends at \(end.formatted(date: .omitted, time: .shortened))")
        }
    }

    #if os(tvOS)
    /// The time bar, reached by pressing down from the buttons. Left and right
    /// move a preview point with no limit, each step longer the longer the
    /// viewer keeps going; Select (or play/pause) jumps there, and leaving
    /// the bar drops the preview.
    private func tvScrubber(position: Double, duration: Double) -> some View {
        Button { commitTVScrub() } label: {
            timeBar(position: position, duration: duration)
                .contentShape(Rectangle())
        }
        .buttonStyle(HiddenChromeWakeStyle())
        .focused($tvFocus, equals: .scrubber)
        .onMoveCommand { direction in
            switch direction {
            case .left: stepTVScrub(forward: false)
            case .right: stepTVScrub(forward: true)
            default: break
            }
        }
        .onChange(of: tvFocus) { _, focus in
            if focus == .scrubber {
                revealChrome(autoHide: false)
            } else if scrubTarget != nil {
                scrubTarget = nil
                model.isScrubbing = false
                scrubRun = 0
                scheduleHide()
            }
        }
    }

    private func stepTVScrub(forward: Bool) {
        guard let duration = model.duration, duration > 0, model.isSeekable else { return }
        let now = Date()
        if now.timeIntervalSince(lastScrubPress) < 0.8, forward == lastScrubForward {
            scrubRun += 1
        } else {
            scrubRun = 0
        }
        lastScrubPress = now
        lastScrubForward = forward

        let step: Double = switch scrubRun {
        case ..<3: 10
        case ..<8: 30
        case ..<14: 60
        default: 120
        }
        let from = scrubTarget ?? model.currentTime
        model.isScrubbing = true
        scrubTarget = max(0, min(duration, from + (forward ? step : -step)))
        revealChrome(autoHide: false)
    }

    private func commitTVScrub() {
        guard let target = scrubTarget else { return }
        model.seek(toSeconds: target)
        scrubTarget = nil
        model.isScrubbing = false
        scrubRun = 0
        if !model.isPlaying { model.togglePlayPause() }
        scheduleHide()
    }

    /// Lands focus on play/pause once the chrome has been drawn.
    private func focusPlay() {
        DispatchQueue.main.async { tvFocus = .play }
    }

    /// Puts focus back in the player if nothing on screen has it. Tried again
    /// a few times, since a view can't take focus until it has been laid out.
    private func claimFocus() {
        Task { @MainActor in
            for _ in 0..<5 {
                try? await Task.sleep(for: .milliseconds(120))
                guard !model.isHoldingForIntro, !showsWatchNext, nextCountdown == nil,
                      tvFocus == nil, !skipFocused else { return }
                tvFocus = chromeVisible ? .play : .wake
            }
        }
    }

    #endif

    // MARK: Menus

    #if os(iOS) || os(macOS)
    /// AVKit's volume control: a speaker that mutes on click, with the slider
    /// sliding out beside it. Collapsed by default so the top row stays as
    /// spare as the system player's.
    @ViewBuilder
    private var volumeControl: some View {
        HStack(spacing: 0) {
            Button {
                if volumeExpanded {
                    model.toggleMute()
                } else {
                    withAnimation(.easeOut(duration: 0.2)) { volumeExpanded = true }
                }
                scheduleHide()
            } label: {
                RoundIconLabel(volumeSymbol, diameter: unit)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.isMuted ? "Unmute" : "Volume")

            if volumeExpanded {
                LevelBar(value: model.isMuted ? 0 : model.volume) { value in
                    model.setVolume(value)
                    revealChrome()
                }
                .frame(width: unit * 1.8)
                .padding(.trailing, unit * 0.4)
                .transition(.opacity.combined(with: .scale(scale: 0.8, anchor: .leading)))
            }
        }
    }

    private var volumeSymbol: String {
        if model.isMuted || model.volume == 0 { return "speaker.slash.fill" }
        if model.volume < 0.34 { return "speaker.wave.1.fill" }
        if model.volume < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }
    #endif

    private var audioMenu: some View {
        Menu {
            ForEach(model.audioTracks, id: \.trackId) { track in
                Button {
                    model.select(track)
                    scheduleHide()
                } label: {
                    Label(track.trackName, systemImage: track.isSelected ? "checkmark" : "")
                }
            }
        } label: {
            RoundIconLabel("waveform", diameter: unit)
        }
        .playerMenuChrome()
        .accessibilityLabel("Audio track")
    }

    private var subtitleMenu: some View {
        Menu {
            if model.textTracks.isEmpty { Text("This copy has no subtitles") }
            Button {
                model.disableSubtitles()
                scheduleHide()
            } label: {
                Label("Off", systemImage: model.textTracks.contains { $0.isSelected } ? "" : "checkmark")
            }
            ForEach(model.textTracks, id: \.trackId) { track in
                Button {
                    model.select(track)
                    scheduleHide()
                } label: {
                    Label(track.trackName, systemImage: track.isSelected ? "checkmark" : "")
                }
            }
        } label: {
            RoundIconLabel("captions.bubble", diameter: unit)
        }
        .playerMenuChrome()
        .accessibilityLabel("Subtitles")
    }

    /// Everything the More menu shows. Add to this when adding to the menu.
    private var moreMenuKey: String {
        "\(unit)|\(model.details)|\(canSeek)|\(model.canSwitchSource)|\(model.rate)|\(model.fit)"
            + "|\(model.subtitleScale)|\(model.supportsTrackAlignment)|\(model.subtitleDelay)|\(model.audioDelay)"
    }

    /// Everything that isn't needed while watching, behind one button.
    private var moreMenu: some View {
        Menu {
            if !model.details.isEmpty { Section(model.details) { moreItems } } else { moreItems }
        } label: {
            RoundIconLabel("ellipsis", diameter: unit)
        }
        .playerMenuChrome()
        .accessibilityLabel("More")
    }

    @ViewBuilder
    private var moreItems: some View {
            if canSeek {
                Button("Start from Beginning", systemImage: "backward.end") {
                    model.seek(toSeconds: 0)
                    scheduleHide()
                }
            }
            if model.canSwitchSource {
                Button("Try Another Copy", systemImage: "arrow.triangle.2.circlepath") {
                    model.switchSource()
                    scheduleHide()
                }
            }
            Divider()
            speedMenu
            fitMenu
            Menu("Subtitle Size", systemImage: "textformat.size") {
                ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { scale in
                    Button {
                        model.setSubtitleScale(scale)
                        scheduleHide()
                    } label: {
                        Label(
                            scale == 1 ? "Normal" : "\(String(format: "%g", scale))×",
                            systemImage: model.subtitleScale == scale ? "checkmark" : ""
                        )
                    }
                }
            }
            // Only the fallback engine carries an alignment dial. Offering one
            // that moves nothing is worse than not offering it.
            if model.supportsTrackAlignment {
                delayControls(
                    title: "Subtitle delay",
                    value: model.subtitleDelay,
                    apply: { model.setSubtitleDelay($0) }
                )
                delayControls(
                    title: "Audio delay",
                    value: model.audioDelay,
                    apply: { model.setAudioDelay($0) }
                )
            }
    }

    /// A menu can't hold a slider, so alignment is nudged in steps — the same
    /// shape as the delay controls in VLC's own players.
    @ViewBuilder
    private func delayControls(
        title: String,
        value: Double,
        apply: @escaping (Double) -> Void
    ) -> some View {
        Menu("\(title) (\(String(format: "%+.1fs", value)))") {
            Button("Earlier (−0.5s)") { apply(value - 0.5); scheduleHide() }
            Button("Later (+0.5s)") { apply(value + 0.5); scheduleHide() }
            Button("Reset") { apply(0); scheduleHide() }
        }
    }

    private var speedMenu: some View {
        Menu("Playback Speed", systemImage: "speedometer") {
            ForEach(NuvioPlayerModel.rates, id: \.self) { rate in
                Button {
                    model.setRate(rate)
                    scheduleHide()
                } label: {
                    Label(
                        rate == 1 ? "Normal" : "\(String(format: "%g", rate))×",
                        systemImage: model.rate == rate ? "checkmark" : ""
                    )
                }
            }
        }
    }

    private var fitMenu: some View {
        Menu("Zoom", systemImage: "aspectratio") {
            ForEach(VideoFit.allCases) { option in
                Button {
                    model.setFit(option)
                    scheduleHide()
                } label: {
                    Label(option.rawValue, systemImage: model.fit == option ? "checkmark" : "")
                }
            }
        }
    }

    // MARK: Keyboard

    #if os(iOS) || os(macOS)
    /// The shortcuts AVPlayer and QuickTime answer to. They hang off buttons
    /// rather than `onKeyPress` because a button's shortcut is live wherever
    /// the focus happens to be, which over a video surface is nowhere.
    private var keyboardShortcuts: some View {
        ZStack {
            shortcut(.space, modifiers: []) { model.togglePlayPause(); revealChrome() }
            shortcut(KeyEquivalent("k"), modifiers: []) { model.togglePlayPause(); revealChrome() }
            shortcut(.leftArrow, modifiers: []) { arrowSkip(-1, shifted: false) }
            shortcut(.rightArrow, modifiers: []) { arrowSkip(1, shifted: false) }
            shortcut(.leftArrow, modifiers: .shift) { arrowSkip(-1, shifted: true) }
            shortcut(.rightArrow, modifiers: .shift) { arrowSkip(1, shifted: true) }
            shortcut(KeyEquivalent("j"), modifiers: []) { skip(by: -NuvioPlayerModel.skipInterval) }
            shortcut(KeyEquivalent("l"), modifiers: []) { skip(by: NuvioPlayerModel.skipInterval) }
            shortcut(.upArrow, modifiers: []) { model.nudgeVolume(0.05); revealChrome() }
            shortcut(.downArrow, modifiers: []) { model.nudgeVolume(-0.05); revealChrome() }
            shortcut(KeyEquivalent("m"), modifiers: []) { model.toggleMute(); revealChrome() }
            #if os(macOS)
            // F is full screen on a Mac, as in QuickTime and YouTube; the
            // fill toggle stays in the fit menu.
            shortcut(KeyEquivalent("f"), modifiers: []) { MacFullScreen.toggle(); revealChrome() }
            #else
            shortcut(KeyEquivalent("f"), modifiers: []) { model.toggleFill(); revealChrome() }
            #endif
            shortcut(KeyEquivalent(","), modifiers: []) { model.stepFrame(forward: false); revealChrome(autoHide: false) }
            shortcut(KeyEquivalent("."), modifiers: []) { model.stepFrame(forward: true); revealChrome(autoHide: false) }
            shortcut(.escape, modifiers: []) {
                #if os(macOS)
                // Esc steps out of full screen first, then closes the player.
                if MacFullScreen.isActive { MacFullScreen.toggle(); return }
                #endif
                close()
            }
        }
        // Present in the hierarchy — a hidden view answers no shortcut — but
        // invisible and out of the way of every gesture above.
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Ten seconds, or a minute with Shift. On a Mac either arrow shortcut can
    /// answer the same press whatever is held, so the keyboard itself is asked.
    private func arrowSkip(_ direction: Double, shifted: Bool) {
        #if os(macOS)
        let shifted = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? shifted
        #endif
        skip(by: direction * (shifted ? 60 : NuvioPlayerModel.skipInterval))
    }

    private func shortcut(
        _ key: KeyEquivalent,
        modifiers: EventModifiers,
        action: @escaping () -> Void
    ) -> some View {
        Button("", action: action)
            .keyboardShortcut(key, modifiers: modifiers)
            .frame(width: 0, height: 0)
    }
    #endif

    // MARK: Behaviour

    #if os(iOS) || os(macOS)
    /// Dragging anywhere across the picture scrubs, which is quicker than
    /// hunting for a thumb on a phone.
    private var scrubGesture: some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { value in
                guard !showsWatchNext, let duration = model.duration, duration > 0, model.isSeekable else { return }
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                // A hold that turns into a drag is a scrub, not a skim.
                model.endSpeedBoost()
                revealChrome(autoHide: false)
                model.isScrubbing = true
                // The window's width, not the display's: on a Mac the player
                // is rarely the size of the screen, and scrubbing against the
                // wrong span makes every drag overshoot.
                let span = size.width > 0 ? size.width : PlatformScreen.width
                let delta = Double(value.translation.width / span) * min(duration, 600)
                scrubTarget = max(0, min(duration, model.currentTime + delta))
            }
            .onEnded { _ in
                if let target = scrubTarget { model.seek(toSeconds: target) }
                scrubTarget = nil
                model.isScrubbing = false
                scheduleHide()
            }
    }

    /// Press and hold anywhere to run at 2×, as in the TV app; letting go
    /// drops back to the speed that was set before. This only reports the hold:
    /// starting the boost here, on every pointer move, let a hold whose end
    /// never arrived switch 2× back on after another speed had been chosen.
    private var boostGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.55)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($isHoldingPicture) { value, holding, _ in
                if case .second(true, _) = value { holding = true }
            }
    }
    #endif

    /// Skips, and shows the running total the way AVKit does: tap three times
    /// quickly and the badge reads "+30s" rather than flashing "+10s" thrice.
    private func skip(by seconds: Double) {
        model.jump(seconds)
        skipReset?.cancel()
        withAnimation(.easeOut(duration: 0.15)) {
            // A change of direction starts the count again.
            skipTotal = (skipTotal * seconds > 0) ? skipTotal + seconds : seconds
        }
        skipReset = Task {
            try? await Task.sleep(for: .seconds(0.8))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) { skipTotal = 0 }
        }
        revealChrome()
    }

    private func close(leavingFullScreen: Bool = true) {
        #if os(macOS)
        // Closing the player hands the library back in a normal window.
        if leavingFullScreen, MacFullScreen.isActive { MacFullScreen.toggle() }
        #endif
        model.stop()
        if let coverDismiss {
            coverDismiss()
        } else {
            dismiss()
        }
    }

    private var scrubberFocused: Bool {
        #if os(tvOS)
        tvFocus == .scrubber
        #else
        false
        #endif
    }

    private func toggleChrome() {
        withAnimation(.easeInOut(duration: 0.2)) { chromeVisible.toggle() }
        if chromeVisible {
            scheduleHide()
        } else {
            // Put away by hand. The pending timer would only re-hide something
            // already hidden, but leaving it running means the next reveal
            // inherits whatever was left of its four seconds.
            hideTask?.cancel()
            volumeExpanded = false
        }
    }

    private func revealChrome(autoHide: Bool = true) {
        if !chromeVisible {
            withAnimation(.easeInOut(duration: 0.2)) { chromeVisible = true }
        }
        if autoHide { scheduleHide() } else { hideTask?.cancel() }
    }

    /// The chrome retreats on its own, but never while paused or stalled —
    /// there is nothing to watch behind it.
    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, model.isPlaying else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                chromeVisible = false
                volumeExpanded = false
            }
        }
    }
}

// MARK: - Pieces

#if os(tvOS)
/// No lift, no highlight: the wake target is invisible by design.
private struct HiddenChromeWakeStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
#endif

/// The metrics the chrome is drawn to, kept in one place because the phone and
/// the television want the same design at very different sizes.
private enum PlayerChrome {
    #if os(tvOS)
    static let topInset: CGFloat = 50
    static let bottomInset: CGFloat = 60
    static let noticeLiftedInset: CGFloat = 260
    static let captionFont: Font = .callout
    #elseif os(macOS)
    // Between the phone's and the television's: a Mac is viewed from about a
    // metre, with a pointer rather than a thumb or a remote. The top row has
    // to start below the window's toolbar strip: see `WindowStrip`.
    static let topInset: CGFloat = WindowStrip.clearance
    static let bottomInset: CGFloat = 30
    static let noticeLiftedInset: CGFloat = 180
    static let captionFont: Font = .callout
    #else
    static let topInset: CGFloat = 14
    static let bottomInset: CGFloat = 22
    static let noticeLiftedInset: CGFloat = 150
    static let captionFont: Font = .footnote
    #endif

    /// Glass for something floating over the picture.
    ///
    /// `.clear` rather than `.regular`: over media, Apple's rule is that the
    /// glass lets the content through and the *content* is dimmed to carry the
    /// legibility, which is what the scrim under the chrome is for. Regular
    /// glass over a film reads as a frosted slab sitting on top of it.
    static let overMedia: Glass = .clear

    /// Glass for the controls: the full Liquid Glass material, which refracts
    /// the picture, adapts to its brightness and answers a press.
    static let control: Glass = .regular.interactive()

    /// Glass for something carrying text to read — the failure card, the
    /// opening panel. These are app surfaces that happen to be over video, and
    /// they take the full material so the words hold at any brightness.
    static let reading: Glass = .regular
}

/// The time bar. Not a `Slider`: AVPlayer's bar fills solid white behind the
/// playhead, swells under the finger and grows a knob while it is being
/// dragged — and tvOS has no `Slider` at all, so the bar is drawn by hand for
/// both.
private struct TimeBar: View {
    let position: Double
    let duration: Double
    let isScrubbing: Bool
    let unit: CGFloat
    let onScrub: (Double) -> Void
    let onCommit: (Double) -> Void

    private var height: CGFloat { unit * (isScrubbing ? 0.26 : 0.14) }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let fraction = duration > 0 ? min(max(position / duration, 0), 1) : 0

            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25))
                Capsule()
                    .fill(.white)
                    .frame(width: max(height, width * fraction))
            }
            .frame(height: height)
            .frame(maxHeight: .infinity)
            #if os(iOS) || os(macOS)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        onScrub(target(at: value.location.x, width: width))
                    }
                    .onEnded { value in
                        onCommit(target(at: value.location.x, width: width))
                    }
            )
            #endif
        }
        .frame(height: unit * 0.6)
        .animation(.easeOut(duration: 0.18), value: isScrubbing)
    }

    private func target(at x: CGFloat, width: CGFloat) -> Double {
        guard width > 0 else { return 0 }
        return min(max(Double(x / width), 0), 1) * duration
    }
}

#if os(iOS) || os(macOS)
/// A small 0…1 bar in the time bar's idiom, for volume.
private struct LevelBar: View {
    let value: Double
    let onChange: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.28))
                Capsule()
                    .fill(.white)
                    .frame(width: max(4, width * min(max(value, 0), 1)))
            }
            .frame(height: 5)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard width > 0 else { return }
                        onChange(min(max(Double(drag.location.x / width), 0), 1))
                    }
            )
        }
        .frame(height: 26)
        .accessibilityLabel("Volume")
    }
}
#endif

/// The round glyph button the chrome is built from.
private struct RoundIcon: View {
    let systemName: String
    let label: String
    let diameter: CGFloat
    let action: () -> Void

    init(_ systemName: String, label: String, diameter: CGFloat, action: @escaping () -> Void) {
        self.systemName = systemName
        self.label = label
        self.diameter = diameter
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            RoundIconLabel(systemName, diameter: diameter)
        }
        .playerButtonStyle()
        .accessibilityLabel(label)
    }
}

private extension View {
    /// The label draws the whole control, so the system adds nothing: no
    /// platter on the television, no bezel on the Mac.
    @ViewBuilder
    func playerButtonStyle() -> some View {
        #if os(tvOS)
        buttonStyle(HiddenChromeWakeStyle())
        #else
        buttonStyle(.plain)
        #endif
    }

    /// Strips a `Menu` back to the glyph it hangs off, which would otherwise
    /// get a bordered well and a disclosure chevron.
    func playerMenuChrome() -> some View {
        menuStyle(.button)
            .playerButtonStyle()
            .menuIndicator(.hidden)
    }
}

/// Neighbouring controls on one piece of glass, as in a system toolbar.
private struct GlassGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 0) { content }
            .glassEffect(PlayerChrome.control, in: .capsule)
    }
}

/// The words on the skip button: glass, turning white with dark text when the
/// remote is on it.
private struct SkipSegmentLabel: View {
    let text: String
    let unit: CGFloat
    @Environment(\.isFocused) private var isFocused

    private var isLit: Bool {
        #if os(tvOS)
        isFocused
        #else
        false
        #endif
    }

    var body: some View {
        Text(text)
            .font(.system(size: unit * 0.4, weight: .semibold))
            .foregroundStyle(isLit ? .black : .white)
            .padding(.horizontal, unit * 0.5)
            .frame(height: unit)
            .background(isLit ? Color.white : .clear, in: .capsule)
            .glassEffect(PlayerChrome.control, in: .capsule)
            .contentShape(.capsule)
            .scaleEffect(isLit ? 1.06 : 1)
            .animation(.easeOut(duration: 0.15), value: isLit)
    }
}

/// A glyph with room around it to tap. Whatever holds it brings the glass.
private struct RoundIconLabel: View {
    let systemName: String
    let diameter: CGFloat
    /// On the television the focused control turns white, so its glyph has to
    /// turn dark to stay readable.
    @Environment(\.isFocused) private var isFocused

    init(_ systemName: String, diameter: CGFloat) {
        self.systemName = systemName
        self.diameter = diameter
    }

    private var isLit: Bool {
        #if os(tvOS)
        isFocused
        #else
        false
        #endif
    }

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: diameter * 0.4, weight: .semibold))
            .foregroundStyle(isLit ? .black : .white)
            // The glyph swaps in place rather than the button redrawing.
            .contentTransition(.symbolEffect(.replace))
            .frame(width: diameter, height: diameter)
            .background(isLit ? Color.white : .clear, in: .circle)
            .contentShape(.circle)
            .scaleEffect(isLit ? 1.12 : 1)
            .animation(.easeOut(duration: 0.15), value: isLit)
    }
}

/// A menu that is only rebuilt when `key`, a description of what it shows,
/// changes. The player redraws on every tick of the clock, and on a Mac each
/// redraw reset an open menu: nothing stayed highlighted and no submenu, the
/// speeds among them, could open while a film was playing.
private struct SteadyMenu<Content: View>: View, Equatable {
    nonisolated let key: String
    @ViewBuilder let content: () -> Content

    nonisolated static func == (a: Self, b: Self) -> Bool { a.key == b.key }

    var body: some View { content() }
}

#if os(macOS)
import AppKit

/// The Mac player draws over the main window, so full screen is the window's.
enum MacFullScreen {
    static var window: NSWindow? {
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain }
    }

    static var isActive: Bool {
        window?.styleMask.contains(.fullScreen) ?? false
    }

    static func toggle() {
        guard let window else { return }
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.toggleFullScreen(nil)
    }
}
#endif
