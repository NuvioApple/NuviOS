#if os(tvOS) || os(macOS)
import SwiftUI
import Combine

// Live TV: a short, vetted list of free channels that publish their own
// streams (news, weather, nature, a few entertainment feeds). The list ships
// inside the app as `LiveChannels.json`, so there is no server to run and
// nothing to configure; the player is the same one every other title uses.

// MARK: - Sizing

/// The layout is drawn for a television across the room; a Mac window is read
/// from arm's length, so every measurement shrinks there.
private func lv(_ value: CGFloat) -> CGFloat {
    #if os(macOS)
    (value * 0.58).rounded()
    #else
    value
    #endif
}

/// "Focused" on the TV is "under the pointer" on the Mac.
private struct LiveFocusReader<Content: View>: View {
    @ViewBuilder var content: (Bool) -> Content
    #if os(macOS)
    @State private var hovering = false
    var body: some View {
        content(hovering)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
    #else
    var body: some View { FocusReader(content: content) }
    #endif
}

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
            headers: headers,
            isLiveChannel: true
        )
    }
}

private struct LiveChannelFile: Decodable {
    let channels: [LiveChannel]
}

/// One country's channels, from `LiveCountries.json` (built from iptv-org by
/// `scripts/build_live_countries.py`).
struct LiveCountry: Identifiable, Decodable {
    let code: String
    let name: String
    let flag: String
    let channels: [LiveChannel]
    var id: String { code }
}

private struct LiveCountryFile: Decodable {
    let countries: [LiveCountry]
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

    @Published private(set) var countries: [LiveCountry] = []
    /// The profile's imported M3U playlists, one group each.
    @Published private(set) var playlists: [LiveGroup] = []

    func loadPlaylists(profileID: Int) async {
        var loaded: [LiveGroup] = []
        for link in ImportedLinks.links(profileID: profileID) where link.kind == .playlist {
            guard let url = URL(string: link.url),
                  let data = try? await ImportedLinks.download(url) else { continue }
            let channels = Self.parsePlaylist(String(decoding: data, as: UTF8.self), name: link.title)
            if !channels.isEmpty { loaded.append(LiveGroup(name: link.title, channels: channels)) }
        }
        playlists = loaded
    }

    /// `#EXTINF:-1 tvg-logo="…",Name`, any `#EXTVLCOPT` headers, then the address.
    private static func parsePlaylist(_ text: String, name playlist: String) -> [LiveChannel] {
        func attribute(_ key: String, in line: String) -> String? {
            guard let start = line.range(of: key + "=\""),
                  let end = line[start.upperBound...].firstIndex(of: "\"") else { return nil }
            let value = String(line[start.upperBound..<end])
            return value.isEmpty ? nil : value
        }
        var result: [LiveChannel] = []
        var seen = Set<String>()
        var info: String?
        var referrer: String?
        var agent: String?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXTINF") {
                info = line
                referrer = attribute("http-referrer", in: line)
                agent = attribute("http-user-agent", in: line)
            } else if line.hasPrefix("#EXTVLCOPT:http-referrer=") {
                referrer = String(line.drop { $0 != "=" }.dropFirst())
            } else if line.hasPrefix("#EXTVLCOPT:http-user-agent=") {
                agent = String(line.drop { $0 != "=" }.dropFirst())
            } else if !line.hasPrefix("#"), let header = info {
                info = nil
                guard seen.insert(line).inserted else { continue }
                // The name follows the first comma outside the quoted attributes.
                let afterQuotes = header.lastIndex(of: "\"") ?? header.startIndex
                let title = header[afterQuotes...].firstIndex(of: ",")
                    .map { String(header[header.index(after: $0)...]).trimmingCharacters(in: .whitespaces) }
                result.append(LiveChannel(
                    id: line, name: title ?? line,
                    group: attribute("group-title", in: header) ?? playlist,
                    country: nil, logo: attribute("tvg-logo", in: header), url: line,
                    quality: nil, referrer: referrer, userAgent: agent
                ))
            }
        }
        return result
    }

    /// The family's own countries lead; the rest follow alphabetically.
    private static let homeCountries = ["ZA", "UK"]

    private func loadCountries() {
        guard let url = Bundle.main.url(forResource: "LiveCountries", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(LiveCountryFile.self, from: data)
        else { return }
        let first = Self.homeCountries.compactMap { code in file.countries.first { $0.code == code } }
        countries = first + file.countries.filter { !Self.homeCountries.contains($0.code) }
    }

    /// Channels whose name holds every word typed, from the built-in list, the
    /// countries and the imported playlists.
    func search(_ query: String, limit: Int = 60) -> [LiveChannel] {
        let words = query.split(separator: " ").map(String.init)
        guard query.count >= 2, !words.isEmpty else { return [] }
        var seen = Set<String>()
        var found: [LiveChannel] = []
        let everything = [playlists.flatMap(\.channels), all, countries.flatMap(\.channels)].joined()
        for channel in everything
        where words.allSatisfy({ channel.name.localizedStandardContains($0) }) && seen.insert(channel.url).inserted {
            found.append(channel)
            if found.count == limit { break }
        }
        return found
    }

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
        loadCountries()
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
    /// Supplies the sports collections and the addons that fill them.
    @ObservedObject var model: HomeViewModel
    @Environment(\.palette) private var palette
    @Environment(\.shellBarPress) private var barPress
    @EnvironmentObject private var profiles: ProfileStore
    @State private var openFolder: OpenFolder?
    @StateObject private var store = LiveTVStore()
    @State private var playing: PlaybackRequest?
    @State private var category: LiveCategory = .all
    @AppStorage("liveCountry") private var countryCode = "ZA"
    @State private var mode: LiveMode = .guide
    @State private var now = Date()
    /// Entering the screen from the main bar lands on the Browse / Guide / DVR
    /// switcher first, and the channels come after it.
    @Namespace private var liveFocus

    private let tick = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    /// How much time the grid shows.
    private let windowMinutes: Double = 150

    var body: some View {
        NavigationStack {
            screen
                .platformHiddenNavigationBar()
                .navigationDestination(item: $openFolder) { open in
                    FolderScreen(open: open, addons: model.addons)
                }
        }
        .onChange(of: barPress) { _, press in
            if press.tab == .live { openFolder = nil }
        }
        .platformPlayerCover(item: $playing) { request in
            NuvioPlayerScreen(request: request)
        }
    }

    /// Collections made of live content, as opposed to films and shows.
    private var sportsCollections: [MediaCollection] {
        model.collections.filter { collection in
            collection.folders.contains { folder in
                folder.addonSources.contains { source in
                    ["sport", "sports", "tv", "channel"].contains(source.addonCatalog?.type.lowercased() ?? "")
                }
            }
        }
    }

    private var sportsShelves: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: lv(30)) {
                ForEach(sportsCollections) { collection in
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
        }
        .focusSection()
    }

    private var screen: some View {
        ZStack {
            NuvioBackground()

            if store.failed {
                VStack(spacing: lv(14)) {
                    Image(systemName: "tv.slash").font(.system(size: lv(54), weight: .semibold))
                    Text("Live TV isn't available").font(.system(size: lv(34), weight: .bold))
                    Text("The channel list couldn't be read.")
                        .font(.system(size: lv(24))).foregroundStyle(.white.opacity(0.6))
                }
                .foregroundStyle(.white)
            } else {
                VStack(alignment: .leading, spacing: lv(22)) {
                    modePicker
                    if mode == .countries {
                        HStack(alignment: .top, spacing: lv(40)) {
                            countryRail
                            channelGrid(country?.channels ?? [])
                                .id(country?.code)
                        }
                    } else if mode == .sports {
                        sportsShelves
                    } else if mode == .dvr {
                        dvrPlaceholder
                    } else {
                        HStack(alignment: .top, spacing: lv(40)) {
                            rail
                            if mode == .guide { guideGrid } else { browseGrid }
                        }
                    }
                }
                .focusScope(liveFocus)
                .padding(.horizontal, lv(80))
                #if os(macOS)
                .padding(.top, 16)
                #else
                .padding(.top, 100)
                #endif
            }
        }
        .task { store.loadIfNeeded(); await store.refreshGuide() }
        // Runs each time the page appears, so a link just imported shows up.
        .task(id: profiles.current.effectiveAddonProfileID) {
            await store.loadPlaylists(profileID: profiles.current.effectiveAddonProfileID)
        }
        .onReceive(tick) { now = $0 }
    }

    // MARK: Mode picker

    private var modePicker: some View {
        HStack(spacing: lv(6)) {
            // Sports appears once there is a sports collection to put in it.
            ForEach(LiveMode.allCases.filter { $0 != .sports || !sportsCollections.isEmpty }) { item in
                Button { mode = item } label: {
                    Text(item.title)
                        .font(.system(size: lv(26), weight: .semibold, design: .rounded))
                        .foregroundStyle(mode == item ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .frame(width: lv(270))
                        .padding(.vertical, lv(12))
                }
                .buttonStyle(LiveRailButtonStyle(selected: mode == item))
                .prefersDefaultFocus(mode == item, in: liveFocus)
            }
        }
        .padding(lv(6))
        .background(Capsule().fill(.ultraThinMaterial))
        // The section spans the full width, so pressing down from the main
        // bar lands here, and pressing up from any channel or category
        // returns here before it reaches the bar.
        .frame(maxWidth: .infinity)
        .focusSection()
    }

    private var dvrPlaceholder: some View {
        VStack(spacing: lv(14)) {
            Image(systemName: "record.circle").font(.system(size: lv(64), weight: .light))
            Text("DVR is coming").font(.system(size: lv(38), weight: .semibold, design: .rounded))
            Text("Record a show from the guide and watch it later.")
                .font(.system(size: lv(24))).foregroundStyle(.white.opacity(0.6))
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Browse

    private var browseGrid: some View {
        channelGrid(channels(in: category))
    }

    private var country: LiveCountry? {
        store.countries.first { $0.code == countryCode } ?? store.countries.first
    }

    private var countryRail: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: lv(8)) {
                ForEach(store.countries) { item in
                    Button {
                        countryCode = item.code
                    } label: {
                        Text("\(item.flag)  \(item.name)")
                            .font(.system(size: lv(26), weight: country?.code == item.code ? .semibold : .medium, design: .rounded))
                            .foregroundStyle(country?.code == item.code ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                            .lineLimit(1)
                            .padding(.horizontal, lv(20))
                            .padding(.vertical, lv(14))
                            .frame(width: lv(340), alignment: .leading)
                    }
                    .buttonStyle(LiveRailButtonStyle(selected: country?.code == item.code))
                }
            }
            .padding(.vertical, lv(20))
        }
        .frame(width: lv(360))
        .focusSection()
    }

    private func channelGrid(_ rows: [LiveChannel]) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: lv(36)), count: 3), spacing: lv(40)) {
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
            .padding(.horizontal, lv(20)).padding(.vertical, lv(30))

            Text("Programme images from the guide feeds, TVmaze and TMDB. This product uses the TMDB API but is not endorsed or certified by TMDB.")
                .font(.system(size: lv(18), design: .rounded)).foregroundStyle(.white.opacity(0.4))
                .padding(.horizontal, lv(20)).padding(.bottom, lv(40))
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
        list.insert(contentsOf: store.playlists.map { .playlist($0.name) }, at: 2)
        list += store.groups.map { .group($0.name) }
        return list
    }

    private func channels(in category: LiveCategory) -> [LiveChannel] {
        switch category {
        case .recents: store.recents.compactMap { id in
            store.all.first { $0.id == id }
                ?? store.countries.lazy.flatMap(\.channels).first { $0.id == id }
                ?? store.playlists.lazy.flatMap(\.channels).first { $0.id == id }
        }
        case .all: store.all
        case .uk: store.all.filter { $0.country == "GB" }
        case .group(let name): store.groups.first { $0.name == name }?.channels ?? []
        case .playlist(let name): store.playlists.first { $0.name == name }?.channels ?? []
        }
    }

    private var rail: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: lv(8)) {
                ForEach(categories) { item in
                    Button {
                        category = item
                    } label: {
                        Text(item.title)
                            .font(.system(size: lv(28), weight: category == item ? .semibold : .medium, design: .rounded))
                            .foregroundStyle(category == item ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                            .padding(.horizontal, lv(26))
                            .padding(.vertical, lv(14))
                            .frame(width: lv(240), alignment: .leading)
                    }
                    .buttonStyle(LiveRailButtonStyle(selected: category == item))
                }
            }
            .padding(.vertical, lv(20))
        }
        .frame(width: lv(250))
        .focusSection()
    }

    // MARK: Guide

    private var windowStart: Date {
        let t = now.timeIntervalSince1970
        return Date(timeIntervalSince1970: floor(t / 1800) * 1800)
    }

    private var guideGrid: some View {
        GeometryReader { proxy in
            let logoWidth: CGFloat = lv(190)
            let gridWidth = proxy.size.width - logoWidth - lv(14)
            let ppm = gridWidth / windowMinutes
            let rows = channels(in: category)

            VStack(alignment: .leading, spacing: lv(10)) {
                timeHeader(logoWidth: logoWidth, gridWidth: gridWidth, ppm: ppm)

                if rows.isEmpty {
                    Text(category == .recents ? "Channels you watch show up here." : "No channels here.")
                        .font(.system(size: lv(26))).foregroundStyle(.white.opacity(0.5))
                        .padding(.top, lv(40))
                } else {
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: lv(10)) {
                            ForEach(rows) { channel in
                                guideRow(channel, logoWidth: logoWidth, gridWidth: gridWidth, ppm: ppm)
                            }
                        }
                        .padding(.vertical, lv(12))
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
                .font(.system(size: lv(18), weight: .semibold, design: .rounded)).tracking(0.8)
                .foregroundStyle(.white.opacity(0.5))
            ForEach(0..<Int(windowMinutes / 30), id: \.self) { i in
                Text(windowStart.addingTimeInterval(Double(i) * 1800).formatted(date: .omitted, time: .shortened))
                    .font(.system(size: lv(20), weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.65))
                    .offset(x: logoWidth + lv(14) + CGFloat(i) * 30 * ppm)
            }
        }
        .frame(height: lv(30), alignment: .topLeading)
    }

    private func nowLine(logoWidth: CGFloat, ppm: CGFloat) -> some View {
        let minutes = now.timeIntervalSince(windowStart) / 60
        return Rectangle()
            .fill(Color(red: 1.0, green: 0.27, blue: 0.4).opacity(0.9))
            .frame(width: lv(3))
            .clipShape(Capsule())
            .shadow(color: Color(red: 1.0, green: 0.27, blue: 0.4).opacity(0.5), radius: lv(6))
            .offset(x: logoWidth + lv(14) + CGFloat(minutes) * ppm)
            .allowsHitTesting(false)
    }

    private func guideRow(_ channel: LiveChannel, logoWidth: CGFloat, gridWidth: CGFloat, ppm: CGFloat) -> some View {
        let end = windowStart.addingTimeInterval(windowMinutes * 60)
        let shows = store.programmes(for: channel).filter { $0.end > windowStart && $0.start < end }

        return HStack(spacing: lv(14)) {
            LiveLogo(channel: channel)
                .frame(width: logoWidth, height: lv(104))
                .background(
                    RoundedRectangle(cornerRadius: lv(20), style: .continuous)
                        .fill(.ultraThinMaterial)
                        .overlay(RoundedRectangle(cornerRadius: lv(20), style: .continuous)
                            .strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
                )

            ZStack(alignment: .topLeading) {
                if shows.isEmpty {
                    block(channel, title: channel.name, detail: nil, isOnNow: true,
                          x: 0, width: gridWidth)
                } else {
                    // Slivers too narrow to read are folded into the block before them.
                    let slots: [(show: LiveProgramme, x: CGFloat, width: CGFloat)] = shows.compactMap { show in
                        let from = max(show.start, windowStart)
                        let to = min(show.end, end)
                        let width = CGFloat(to.timeIntervalSince(from) / 60) * ppm
                        guard width >= lv(120) else { return nil }
                        return (show, CGFloat(from.timeIntervalSince(windowStart) / 60) * ppm, width)
                    }
                    ForEach(Array(slots.enumerated()), id: \.offset) { i, slot in
                        let next = i + 1 < slots.count ? slots[i + 1].x : slot.x + slot.width
                        block(channel, title: slot.show.title,
                              detail: nil, isOnNow: slot.show.start <= now && slot.show.end > now,
                              x: slot.x, width: max(slot.width, next - slot.x))
                    }
                }
            }
            .frame(width: gridWidth, height: lv(104), alignment: .topLeading)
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
        let limit = max(18, Int((width - lv(40)) / lv(12.5)) * 2 + 6)
        guard t.count > limit else { return t }
        let cut = t.prefix(limit)
        let words = cut.split(separator: " ", omittingEmptySubsequences: true)
        let kept = words.count > 1 ? words.dropLast() : words[...]
        return kept.joined(separator: " ") + "…"
    }

    private func block(_ channel: LiveChannel, title: String, detail: String?, isOnNow: Bool, x: CGFloat, width: CGFloat) -> some View {
        Button {
            store.noteWatched(channel)
            playing = channel.request
        } label: {
            VStack(alignment: .leading, spacing: lv(5)) {
                if isOnNow {
                    LiveBadge()
                } else if let detail {
                    Text(detail).font(.system(size: lv(15), weight: .semibold, design: .rounded)).tracking(0.6)
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                Text(shortTitle(title, width: width)).font(.system(size: lv(26), weight: .semibold, design: .rounded)).foregroundStyle(.primary).lineLimit(2).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, lv(20)).padding(.vertical, lv(10))
            .frame(width: max(0, width - lv(5)), height: lv(104), alignment: .topLeading)
        }
        .buttonStyle(LiveBlockButtonStyle())
        .offset(x: x)
    }
}

// MARK: - Pieces

enum LiveMode: String, CaseIterable, Identifiable {
    case browse, guide, countries, sports, dvr
    var id: String { rawValue }
    var title: String {
        switch self {
        case .browse: "Browse"
        case .guide: "Guide"
        case .countries: "Countries"
        case .sports: "Sports"
        case .dvr: "DVR"
        }
    }
}

private struct BrowseCard: View {
    let channel: LiveChannel
    let show: LiveProgramme?
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: lv(14)) {
            ZStack {
                RoundedRectangle(cornerRadius: lv(22), style: .continuous)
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
                                    img.resizable().scaledToFill().blur(radius: lv(30)).opacity(0.7)
                                    img.resizable().scaledToFit()
                                }
                            } else {
                                img.resizable().scaledToFill()
                            }
                        default: LiveLogoImage(channel: channel).padding(.horizontal, lv(60)).padding(.vertical, lv(40))
                        }
                    }
                } else {
                    LiveLogoImage(channel: channel).padding(.horizontal, lv(60)).padding(.vertical, lv(40))
                }
                LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
                VStack {
                    HStack {
                        LiveBadge()
                        Spacer()
                    }
                    Spacer()
                }
                .padding(lv(14))
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: lv(22), style: .continuous))

            VStack(alignment: .leading, spacing: lv(8)) {
                Text(show?.title ?? channel.name)
                    .font(.system(size: lv(26), weight: .semibold, design: .rounded)).lineLimit(1)
                // The related channel: its logo and name.
                HStack(spacing: lv(10)) {
                    LiveLogoImage(channel: channel).frame(width: lv(44), height: lv(26))
                    Text(channel.name)
                        .font(.system(size: lv(21), design: .rounded)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                }
            }
            .foregroundStyle(.white)
        }
    }
}

private struct LiveBadge: View {
    var body: some View {
        HStack(spacing: lv(6)) {
            Circle().fill(Color.red).frame(width: lv(9), height: lv(9))
            Text("LIVE").font(.system(size: lv(15), weight: .heavy, design: .rounded)).tracking(0.6)
        }
        .foregroundStyle(.white).padding(.horizontal, lv(10)).padding(.vertical, lv(3))
        .background(Capsule().fill(.black.opacity(0.5)))
    }
}

private struct LiveCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        LiveFocusReader { isFocused in
            configuration.label
                .scaleEffect(configuration.isPressed ? 0.97 : (isFocused ? 1.06 : 1))
                .shadow(color: .black.opacity(isFocused ? 0.45 : 0), radius: lv(22), y: 12)
                .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isFocused)
        }
    }
}

enum LiveCategory: Hashable, Identifiable {
    case recents, all, uk, group(String), playlist(String)
    var id: Self { self }
    var title: String {
        switch self {
        case .recents: "Recents"
        case .all: "All"
        case .uk: "UK"
        case .group(let name), .playlist(let name): name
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
                case .failure: Text(channel.name).font(.system(size: lv(26), weight: .heavy)).foregroundStyle(.white.opacity(0.85))
                default: Color.clear
                }
            }
        } else {
            Text(channel.name).font(.system(size: lv(26), weight: .heavy)).foregroundStyle(.white.opacity(0.85))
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
                .padding(.horizontal, lv(28)).padding(.vertical, lv(16))
            } else {
                initials
            }
        }
    }

    private var initials: some View {
        Text(channel.name)
            .font(.system(size: lv(22), weight: .heavy))
            .foregroundStyle(.white.opacity(0.85))
            .multilineTextAlignment(.center).lineLimit(2).padding(.horizontal, lv(10))
    }
}

private struct LiveRailButtonStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        LiveFocusReader { isFocused in
            configuration.label
                .background(
                    Capsule(style: .continuous)
                        .fill(isFocused ? AnyShapeStyle(Color.white.opacity(0.30)) : (selected ? AnyShapeStyle(.thinMaterial) : AnyShapeStyle(Color.clear)))
                )
                .scaleEffect(isFocused ? 1.05 : 1)
                .shadow(color: .black.opacity(isFocused ? 0.35 : 0), radius: lv(14), y: 8)
                .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isFocused)
        }
    }
}

private struct LiveBlockButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        LiveFocusReader { isFocused in
            let shape = RoundedRectangle(cornerRadius: lv(20), style: .continuous)
            configuration.label
                .background(
                    shape.fill(isFocused ? AnyShapeStyle(Color.white.opacity(0.26)) : AnyShapeStyle(.ultraThinMaterial))
                )
                .overlay(shape.strokeBorder(Color.white.opacity(isFocused ? 0.85 : 0.10), lineWidth: isFocused ? 2.5 : 1))
                .scaleEffect(configuration.isPressed ? 0.98 : (isFocused ? 1.0 : 1))
                .shadow(color: .black.opacity(isFocused ? 0.4 : 0), radius: lv(18), y: 10)
                .zIndex(isFocused ? 1 : 0)
                .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isFocused)
        }
    }
}
#endif
