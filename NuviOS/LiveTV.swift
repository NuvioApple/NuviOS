#if os(tvOS)
import SwiftUI
import Combine

// Live TV: a short, vetted list of free channels that publish their own
// streams (news, weather, nature, a few entertainment feeds). The list ships
// inside the app as `LiveChannels.json`, so there is no server to run and
// nothing to configure; the player is the same one every other title uses.

// MARK: - Model

struct LiveChannel: Identifiable, Hashable, Decodable {
    let id: String
    let name: String
    let group: String
    let country: String?
    let logo: String?
    let url: String
    let quality: String?
    let referrer: String?
    let userAgent: String?

    /// What the player needs to open this channel. No resume key: a live
    /// channel has no place to come back to, and nothing about watching one
    /// belongs on the Continue Watching shelf.
    var request: PlaybackRequest? {
        guard let streamURL = URL(string: url) else { return nil }
        var headers: [String: String] = [:]
        if let referrer { headers["Referer"] = referrer }
        if let userAgent { headers["User-Agent"] = userAgent }
        return PlaybackRequest(
            url: streamURL,
            title: name,
            subtitle: "Live · \(group)",
            headers: headers
        )
    }
}

private struct LiveChannelFile: Decodable {
    let channels: [LiveChannel]
}

/// One shelf of the Live screen.
struct LiveGroup: Identifiable {
    let name: String
    let channels: [LiveChannel]
    var id: String { name }
}

@MainActor
final class LiveTVStore: ObservableObject {
    @Published private(set) var groups: [LiveGroup] = []
    @Published private(set) var failed = false
    /// Now/next listings by channel id, from the bundled `LiveGuide.json`.
    /// A channel with no entry is simply "Live".
    @Published private(set) var guide: [String: [LiveProgramme]] = [:]
    private var guideGenerated: Double = 0
    @Published private(set) var recents: [String] = UserDefaults.standard.stringArray(forKey: "liveRecents") ?? []

    var all: [LiveChannel] { groups.flatMap(\.channels) }

    func noteWatched(_ channel: LiveChannel) {
        recents.removeAll { $0 == channel.id }
        recents.insert(channel.id, at: 0)
        recents = Array(recents.prefix(14))
        UserDefaults.standard.set(recents, forKey: "liveRecents")
    }

    func programmes(for channel: LiveChannel) -> [LiveProgramme] { guide[channel.id] ?? [] }

    /// The order shelves appear in, most-watched first. Anything the file adds
    /// later lands after these, alphabetically, rather than being dropped.
    private static let order = ["News", "Weather", "Science", "Sports", "Entertainment", "Music", "Kids", "Comedy", "Movies", "Documentary", "Lifestyle"]

    func loadIfNeeded() {
        guard groups.isEmpty else { return }
        guard let url = Bundle.main.url(forResource: "LiveChannels", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(LiveChannelFile.self, from: data)
        else {
            failed = true
            return
        }

        let byGroup = Dictionary(grouping: file.channels, by: \.group)
        let known = Self.order.compactMap { name in
            byGroup[name].map { LiveGroup(name: name, channels: $0) }
        }
        let extra = byGroup.keys
            .filter { !Self.order.contains($0) }
            .sorted()
            .compactMap { name in byGroup[name].map { LiveGroup(name: name, channels: $0) } }
        groups = known + extra
        loadGuide()
    }

    /// Where the refreshed guide lives: a scheduled GitHub Action rebuilds it
    /// every few hours, so the app is never stuck with the listings it shipped with.
    private static let guideURL = URL(string: "https://raw.githubusercontent.com/NuvioApple/NuviOS/main/NuviOS/LiveGuide.json")!
    private static var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("LiveGuide.json")
    }

    /// Starts from the newer of the bundled and the last downloaded guide, then
    /// fetches a fresh one in the background.
    private func loadGuide() {
        var best: (generated: Double, guide: [String: [LiveProgramme]])?
        if let url = Bundle.main.url(forResource: "LiveGuide", withExtension: "json"),
           let data = try? Data(contentsOf: url) { best = Self.parseGuide(data) }
        if let data = try? Data(contentsOf: Self.cacheURL), let cached = Self.parseGuide(data),
           cached.generated > (best?.generated ?? 0) { best = cached }
        if let best { guide = best.guide; guideGenerated = best.generated }
        Task { await refreshGuide() }
    }

    /// Downloads the latest guide if it is newer than the one on screen.
    func refreshGuide() async {
        var request = URLRequest(url: Self.guideURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let fresh = Self.parseGuide(data), fresh.generated > guideGenerated
        else { return }
        try? data.write(to: Self.cacheURL, options: .atomic)
        guide = fresh.guide
        guideGenerated = fresh.generated
    }

    private static func parseGuide(_ data: Data) -> (generated: Double, guide: [String: [LiveProgramme]])? {
        struct File: Decodable { let generated: Double; let programmes: [String: [[Item]]] }
        enum Item: Decodable {
            case n(Double), s(String)
            init(from d: Decoder) throws {
                let c = try d.singleValueContainer()
                if let v = try? c.decode(Double.self) { self = .n(v) } else { self = .s(try c.decode(String.self)) }
            }
        }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { return nil }
        let guide = file.programmes.mapValues { rows in
            let shows: [LiveProgramme] = rows.compactMap { r in
                guard r.count >= 3, case .n(let s) = r[0], case .n(let e) = r[1], case .s(let t) = r[2] else { return nil }
                var image: URL?
                if r.count > 3, case .s(let u) = r[3] { image = URL(string: u) }
                return LiveProgramme(start: Date(timeIntervalSince1970: s), end: Date(timeIntervalSince1970: e), title: t, image: image)
            }
            // Merged feeds repeat listings and overlap by a few seconds; keep one
            // programme per time slot so blocks never stack on each other.
            var clean: [LiveProgramme] = []
            for show in shows.sorted(by: { $0.start < $1.start }) {
                if let last = clean.last, show.start < last.end.addingTimeInterval(-60) { continue }
                clean.append(show)
            }
            return clean
        }
        return (file.generated, guide)
    }
}

struct LiveProgramme: Hashable {
    let start: Date
    let end: Date
    let title: String
    var image: URL? = nil
}

// MARK: - Screen

/// A channel guide: categories down the left, one row per channel, and each
/// row laid out along a shared time axis with what is on now and next.
struct LiveTVScreen: View {
    @Environment(\.palette) private var palette
    @StateObject private var store = LiveTVStore()
    @State private var playing: PlaybackRequest?
    @State private var category: LiveCategory = .all
    @State private var mode: LiveMode = .guide
    @State private var now = Date()
    /// Entering the screen from the main bar lands on the Browse / Guide / DVR
    /// switcher first, and the channels come after it.
    @Namespace private var liveFocus

    private let tick = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    /// How much time the grid shows.
    private let windowMinutes: Double = 150

    var body: some View {
        ZStack {
            NuvioBackground()

            if store.failed {
                VStack(spacing: 14) {
                    Image(systemName: "tv.slash").font(.system(size: 54, weight: .semibold))
                    Text("Live TV isn't available").font(.system(size: 34, weight: .bold))
                    Text("The channel list couldn't be read.")
                        .font(.system(size: 24)).foregroundStyle(.white.opacity(0.6))
                }
                .foregroundStyle(.white)
            } else {
                VStack(alignment: .leading, spacing: 22) {
                    modePicker
                    if mode == .dvr {
                        dvrPlaceholder
                    } else {
                        HStack(alignment: .top, spacing: 40) {
                            rail
                            if mode == .guide { guideGrid } else { browseGrid }
                        }
                    }
                }
                .focusScope(liveFocus)
                .padding(.horizontal, 80)
                .padding(.top, 100)
            }
        }
        .task { store.loadIfNeeded(); await store.refreshGuide() }
        .onReceive(tick) { now = $0 }
        .platformPlayerCover(item: $playing) { request in
            NuvioPlayerScreen(request: request)
        }
    }

    // MARK: Mode picker

    private var modePicker: some View {
        HStack(spacing: 6) {
            ForEach(LiveMode.allCases) { item in
                Button { mode = item } label: {
                    Text(item.title)
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .foregroundStyle(mode == item ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .frame(width: 270)
                        .padding(.vertical, 12)
                }
                .buttonStyle(LiveRailButtonStyle(selected: mode == item))
                .prefersDefaultFocus(mode == item, in: liveFocus)
            }
        }
        .padding(6)
        .background(Capsule().fill(.ultraThinMaterial))
        // The section spans the full width, so pressing down from the main
        // bar lands here, and pressing up from any channel or category
        // returns here before it reaches the bar.
        .frame(maxWidth: .infinity)
        .focusSection()
    }

    private var dvrPlaceholder: some View {
        VStack(spacing: 14) {
            Image(systemName: "record.circle").font(.system(size: 64, weight: .light))
            Text("DVR is coming").font(.system(size: 38, weight: .semibold, design: .rounded))
            Text("Record a show from the guide and watch it later.")
                .font(.system(size: 24)).foregroundStyle(.white.opacity(0.6))
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Browse

    private var browseGrid: some View {
        let rows = channels(in: category)
        return ScrollView(.vertical, showsIndicators: false) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 36), count: 3), spacing: 40) {
                ForEach(rows) { channel in
                    Button {
                        store.noteWatched(channel)
                        playing = channel.request
                    } label: {
                        BrowseCard(channel: channel, show: current(on: channel), now: now)
                    }
                    .buttonStyle(LiveCardButtonStyle())
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 30)

            Text("Programme images from the guide feeds, TVmaze and TMDB. This product uses the TMDB API but is not endorsed or certified by TMDB.")
                .font(.system(size: 18, design: .rounded)).foregroundStyle(.white.opacity(0.4))
                .padding(.horizontal, 20).padding(.bottom, 40)
        }
        .focusSection()
    }

    private func current(on channel: LiveChannel) -> LiveProgramme? {
        store.programmes(for: channel).first { $0.start <= now && $0.end > now }
    }

    // MARK: Categories

    private var categories: [LiveCategory] {
        var list: [LiveCategory] = [.recents, .all]
        if store.all.contains(where: { $0.country == "GB" }) { list.append(.uk) }
        list += store.groups.map { .group($0.name) }
        return list
    }

    private func channels(in category: LiveCategory) -> [LiveChannel] {
        switch category {
        case .recents: store.recents.compactMap { id in store.all.first { $0.id == id } }
        case .all: store.all
        case .uk: store.all.filter { $0.country == "GB" }
        case .group(let name): store.groups.first { $0.name == name }?.channels ?? []
        }
    }

    private var rail: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(categories) { item in
                    Button {
                        category = item
                    } label: {
                        Text(item.title)
                            .font(.system(size: 28, weight: category == item ? .semibold : .medium, design: .rounded))
                            .foregroundStyle(category == item ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                            .padding(.horizontal, 26)
                            .padding(.vertical, 14)
                            .frame(width: 240, alignment: .leading)
                    }
                    .buttonStyle(LiveRailButtonStyle(selected: category == item))
                }
            }
            .padding(.vertical, 20)
        }
        .frame(width: 250)
        .focusSection()
    }

    // MARK: Guide

    private var windowStart: Date {
        let t = now.timeIntervalSince1970
        return Date(timeIntervalSince1970: floor(t / 1800) * 1800)
    }

    private var guideGrid: some View {
        GeometryReader { proxy in
            let logoWidth: CGFloat = 190
            let gridWidth = proxy.size.width - logoWidth - 14
            let ppm = gridWidth / windowMinutes
            let rows = channels(in: category)

            VStack(alignment: .leading, spacing: 10) {
                timeHeader(logoWidth: logoWidth, gridWidth: gridWidth, ppm: ppm)

                if rows.isEmpty {
                    Text(category == .recents ? "Channels you watch show up here." : "No channels here.")
                        .font(.system(size: 26)).foregroundStyle(.white.opacity(0.5))
                        .padding(.top, 40)
                } else {
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 10) {
                            ForEach(rows) { channel in
                                guideRow(channel, logoWidth: logoWidth, gridWidth: gridWidth, ppm: ppm)
                            }
                        }
                        .padding(.vertical, 12)
                        .overlay(alignment: .topLeading) { nowLine(logoWidth: logoWidth, ppm: ppm) }
                    }
                    .id(category)
                }
            }
        }
        .focusSection()
    }

    private func timeHeader(logoWidth: CGFloat, gridWidth: CGFloat, ppm: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            Text("TODAY")
                .font(.system(size: 18, weight: .semibold, design: .rounded)).tracking(0.8)
                .foregroundStyle(.white.opacity(0.5))
            ForEach(0..<Int(windowMinutes / 30), id: \.self) { i in
                Text(windowStart.addingTimeInterval(Double(i) * 1800).formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 20, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.65))
                    .offset(x: logoWidth + 14 + CGFloat(i) * 30 * ppm)
            }
        }
        .frame(height: 30, alignment: .topLeading)
    }

    private func nowLine(logoWidth: CGFloat, ppm: CGFloat) -> some View {
        let minutes = now.timeIntervalSince(windowStart) / 60
        return Rectangle()
            .fill(Color(red: 1.0, green: 0.27, blue: 0.4).opacity(0.9))
            .frame(width: 3)
            .clipShape(Capsule())
            .shadow(color: Color(red: 1.0, green: 0.27, blue: 0.4).opacity(0.5), radius: 6)
            .offset(x: logoWidth + 14 + CGFloat(minutes) * ppm)
            .allowsHitTesting(false)
    }

    private func guideRow(_ channel: LiveChannel, logoWidth: CGFloat, gridWidth: CGFloat, ppm: CGFloat) -> some View {
        let end = windowStart.addingTimeInterval(windowMinutes * 60)
        let shows = store.programmes(for: channel).filter { $0.end > windowStart && $0.start < end }

        return HStack(spacing: 14) {
            LiveLogo(channel: channel)
                .frame(width: logoWidth, height: 104)
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
                )

            ZStack(alignment: .topLeading) {
                if shows.isEmpty {
                    block(channel, title: "Live now", detail: channel.group.uppercased(),
                          x: 0, width: gridWidth)
                } else {
                    // Slivers too narrow to read are folded into the block before them.
                    let slots: [(show: LiveProgramme, x: CGFloat, width: CGFloat)] = shows.compactMap { show in
                        let from = max(show.start, windowStart)
                        let to = min(show.end, end)
                        let width = CGFloat(to.timeIntervalSince(from) / 60) * ppm
                        guard width >= 120 else { return nil }
                        return (show, CGFloat(from.timeIntervalSince(windowStart) / 60) * ppm, width)
                    }
                    ForEach(Array(slots.enumerated()), id: \.offset) { i, slot in
                        let next = i + 1 < slots.count ? slots[i + 1].x : slot.x + slot.width
                        block(channel, title: slot.show.title,
                              detail: slot.show.start <= now && slot.show.end > now ? left(slot.show.end) : nil,
                              x: slot.x, width: max(slot.width, next - slot.x))
                    }
                }
            }
            .frame(width: gridWidth, height: 104, alignment: .topLeading)
        }
    }

    /// Guide blocks are small: keep the first clause of a long title, and never
    /// cut mid-word.
    private func shortTitle(_ title: String, width: CGFloat) -> String {
        var t = title
        for sep in [", ", " - ", " – ", " | "] {
            if let r = t.range(of: sep), t.distance(from: t.startIndex, to: r.lowerBound) >= 8 { t = String(t[..<r.lowerBound]) }
        }
        // Two lines of 26pt rounded type fit roughly (width - padding) / 15 characters each.
        let limit = max(18, Int((width - 40) / 12.5) * 2 + 6)
        guard t.count > limit else { return t }
        let cut = t.prefix(limit)
        let words = cut.split(separator: " ", omittingEmptySubsequences: true)
        let kept = words.count > 1 ? words.dropLast() : words[...]
        return kept.joined(separator: " ") + "…"
    }

    private func left(_ end: Date) -> String {
        let m = max(1, Int(end.timeIntervalSince(now) / 60))
        return m >= 60 ? "\(m / 60)H \(m % 60)M LEFT" : "\(m)M LEFT"
    }

    private func block(_ channel: LiveChannel, title: String, detail: String?, x: CGFloat, width: CGFloat) -> some View {
        Button {
            store.noteWatched(channel)
            playing = channel.request
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                if let detail {
                    Text(detail).font(.system(size: 15, weight: .semibold, design: .rounded)).tracking(0.6)
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                Text(shortTitle(title, width: width)).font(.system(size: 26, weight: .semibold, design: .rounded)).foregroundStyle(.primary).lineLimit(2).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            .frame(width: max(0, width - 5), height: 104, alignment: .topLeading)
        }
        .buttonStyle(LiveBlockButtonStyle())
        .offset(x: x)
    }
}

// MARK: - Pieces

enum LiveMode: String, CaseIterable, Identifiable {
    case browse, guide, dvr
    var id: String { rawValue }
    var title: String {
        switch self {
        case .browse: "Browse"
        case .guide: "Guide"
        case .dvr: "DVR"
        }
    }
}

private struct BrowseCard: View {
    let channel: LiveChannel
    let show: LiveProgramme?
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(LinearGradient(colors: [Color.white.opacity(0.16), Color.white.opacity(0.05)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                // The programme's own artwork, like a movie poster; the channel logo
                // stands in when the listing has none.
                if let image = show?.image {
                    AsyncImage(url: image) { phase in
                        switch phase {
                        case .success(let img):
                            if image.fragment == "poster" {
                                // A tall poster: blurred copy behind, the poster whole in front.
                                ZStack {
                                    img.resizable().scaledToFill().blur(radius: 30).opacity(0.7)
                                    img.resizable().scaledToFit()
                                }
                            } else {
                                img.resizable().scaledToFill()
                            }
                        default: LiveLogoImage(channel: channel).padding(.horizontal, 60).padding(.vertical, 40)
                        }
                    }
                } else {
                    LiveLogoImage(channel: channel).padding(.horizontal, 60).padding(.vertical, 40)
                }
                LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
                VStack {
                    Spacer()
                    if let show {
                        ProgressView(value: min(1, max(0, now.timeIntervalSince(show.start) / max(1, show.end.timeIntervalSince(show.start)))))
                            .tint(.white).padding(.horizontal, 18).padding(.bottom, 14)
                    }
                }
                VStack {
                    HStack {
                        HStack(spacing: 6) {
                            Circle().fill(Color.red).frame(width: 9, height: 9)
                            Text("LIVE").font(.system(size: 15, weight: .heavy, design: .rounded)).tracking(0.6)
                        }
                        .foregroundStyle(.white).padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().fill(.black.opacity(0.5)))
                        Spacer()
                    }
                    Spacer()
                }
                .padding(14)
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))

            VStack(alignment: .leading, spacing: 8) {
                Text(show?.title ?? channel.name)
                    .font(.system(size: 26, weight: .semibold, design: .rounded)).lineLimit(1)
                // The related channel: its logo and name.
                HStack(spacing: 10) {
                    LiveLogoImage(channel: channel).frame(width: 44, height: 26)
                    Text(channel.name)
                        .font(.system(size: 21, design: .rounded)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                }
            }
            .foregroundStyle(.white)
        }
    }
}

private struct LiveCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        FocusReader { isFocused in
            configuration.label
                .scaleEffect(configuration.isPressed ? 0.97 : (isFocused ? 1.06 : 1))
                .shadow(color: .black.opacity(isFocused ? 0.45 : 0), radius: 22, y: 12)
                .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isFocused)
        }
    }
}

enum LiveCategory: Hashable, Identifiable {
    case recents, all, uk, group(String)
    var id: Self { self }
    var title: String {
        switch self {
        case .recents: "Recents"
        case .all: "All"
        case .uk: "UK"
        case .group(let name): name
        }
    }
}

private struct LiveLogoImage: View {
    let channel: LiveChannel
    var body: some View {
        if let value = channel.logo, let url = URL(string: value) {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image): image.resizable().scaledToFit()
                case .failure: Text(channel.name).font(.system(size: 26, weight: .heavy)).foregroundStyle(.white.opacity(0.85))
                default: Color.clear
                }
            }
        } else {
            Text(channel.name).font(.system(size: 26, weight: .heavy)).foregroundStyle(.white.opacity(0.85))
        }
    }
}

private struct LiveLogo: View {
    let channel: LiveChannel

    var body: some View {
        ZStack {
            if let value = channel.logo, let url = URL(string: value) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image): image.resizable().scaledToFit()
                    case .failure: initials
                    default: Color.clear
                    }
                }
                .padding(.horizontal, 28).padding(.vertical, 16)
            } else {
                initials
            }
        }
    }

    private var initials: some View {
        Text(channel.name)
            .font(.system(size: 22, weight: .heavy))
            .foregroundStyle(.white.opacity(0.85))
            .multilineTextAlignment(.center).lineLimit(2).padding(.horizontal, 10)
    }
}

private struct LiveRailButtonStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        FocusReader { isFocused in
            configuration.label
                .background(
                    Capsule(style: .continuous)
                        .fill(isFocused ? AnyShapeStyle(Color.white.opacity(0.30)) : (selected ? AnyShapeStyle(.thinMaterial) : AnyShapeStyle(Color.clear)))
                )
                .scaleEffect(isFocused ? 1.05 : 1)
                .shadow(color: .black.opacity(isFocused ? 0.35 : 0), radius: 14, y: 8)
                .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isFocused)
        }
    }
}

private struct LiveBlockButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        FocusReader { isFocused in
            let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
            configuration.label
                .background(
                    shape.fill(isFocused ? AnyShapeStyle(Color.white.opacity(0.26)) : AnyShapeStyle(.ultraThinMaterial))
                )
                .overlay(shape.strokeBorder(Color.white.opacity(isFocused ? 0.85 : 0.10), lineWidth: isFocused ? 2.5 : 1))
                .scaleEffect(configuration.isPressed ? 0.98 : (isFocused ? 1.0 : 1))
                .shadow(color: .black.opacity(isFocused ? 0.4 : 0), radius: 18, y: 10)
                .zIndex(isFocused ? 1 : 0)
                .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isFocused)
        }
    }
}
#endif
