#if os(macOS)
import SwiftUI

/// A show's seasons down the left and the open one's episodes down the right,
/// as on the TV. Built for a pointer rather than a remote: the page itself
/// scrolls, so the list never traps the wheel, and one highlight follows the
/// cursor from row to row.
struct EpisodeListMac: View {
    @EnvironmentObject private var tmdb: TmdbSettings

    let item: MetaItem
    let seasons: [(season: Int, episodes: [MetaVideo])]
    let active: Int?
    let resume: MetaVideo?
    let baseURL: String
    let progress: [String: Double]
    let choose: (Int) -> Void
    let play: (MetaVideo) -> Void

    @Namespace private var glide
    @State private var hovered: String?
    @State private var hoveredSeason: Int?
    /// The row the glass is on. Kept after the cursor leaves, so it fades where
    /// it is.
    @State private var glassRow = 0
    @State private var showsAll = false
    @State private var runtimes: [Int: Int] = [:]

    private static let folded = 6
    private static let picture = CGSize(width: 208, height: 117)
    private static let inset: CGFloat = 10
    private static let rowHeight = picture.height + 2 * inset
    /// The picture's corners run parallel to the glass around it.
    private static let curve: CGFloat = 30

    private var episodes: [MetaVideo] {
        seasons.first { $0.season == active }?.episodes ?? []
    }

    /// Long seasons fold, so the cast is never a mile down, but never above
    /// the episode being watched. One left over isn't worth a button.
    private var visible: [MetaVideo] {
        let watching = episodes.firstIndex { $0.id == resume?.id } ?? 0
        let limit = max(Self.folded, watching + 2)
        return showsAll || episodes.count <= limit + 1 ? episodes : Array(episodes.prefix(limit))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 28) {
            if seasons.count > 1 { seasonColumn }
            episodeColumn
        }
        .task(id: active) {
            runtimes = [:]
            guard let active else { return }
            let found = await CastService.shared.runtimes(for: item, season: active, apiKey: tmdb.effectiveAPIKey)
            if !Task.isCancelled { runtimes = found }
        }
    }

    // MARK: Seasons

    private var seasonColumn: some View {
        VStack(spacing: 10) {
            ForEach(seasons, id: \.season) { season in
                seasonButton(season.season, isActive: season.season == active)
            }
        }
        .frame(width: 156)
        .padding(.top, 10)
    }

    /// Pulls forward under the cursor: larger, brighter, its shadow falling
    /// further away.
    private func seasonButton(_ season: Int, isActive: Bool) -> some View {
        let isLifted = hoveredSeason == season
        return Button {
            withAnimation(.smooth(duration: 0.28)) {
                showsAll = false
                choose(season)
            }
        } label: {
            Text(season == 0 ? "Specials" : "Season \(season)")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isActive ? .black : .white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background {
                    if isActive {
                        Capsule().fill(.white).matchedGeometryEffect(id: "season", in: glide)
                    } else {
                        Color.clear
                            .glassEffect(.regular, in: .capsule)
                            .overlay { Capsule().fill(.white.opacity(isLifted ? 0.14 : 0)) }
                            .overlay { Capsule().strokeBorder(.white.opacity(isLifted ? 0.7 : 0.25), lineWidth: 1) }
                    }
                }
                .contentShape(.capsule)
        }
        .buttonStyle(.pressable)
        .scaleEffect(isLifted ? 1.1 : 1)
        .shadow(color: .black.opacity(isLifted ? 0.5 : 0), radius: 14, y: 8)
        .zIndex(isLifted ? 1 : 0)
        // Outside the scale, so growing can't move the edge under the cursor
        // and set it flickering.
        .contentShape(Rectangle())
        .onHover { inside in
            withAnimation(.spring(duration: 0.3, bounce: 0.25)) {
                if inside { hoveredSeason = season } else if hoveredSeason == season { hoveredSeason = nil }
            }
        }
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    // MARK: Episodes

    private var episodeColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 0) {
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, episode in
                    row(episode, at: index)
                }
            }
            .background(alignment: .top) { hoverGlass }
            .onHover { inside in
                if !inside { withAnimation(.smooth(duration: 0.25)) { hovered = nil } }
            }

            if visible.count < episodes.count {
                Button("Show all \(episodes.count) episodes") {
                    withAnimation(.smooth(duration: 0.3)) { showsAll = true }
                }
                .buttonStyle(.plain)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .glassEffect(.regular.interactive(), in: .capsule)
                .padding(.leading, 10)
                .padding(.top, 10)
            }
        }
        // On a very wide window the running time would drift far from its episode.
        .frame(maxWidth: 1120, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .id(active)
        .transition(.opacity)
        .onChange(of: active) { hovered = nil }
    }

    /// One curved piece of glass, lit along its top edge, that slides to
    /// whichever episode the cursor is on.
    private var hoverGlass: some View {
        let shape = RoundedRectangle(cornerRadius: Self.curve, style: .continuous)
        return shape
            .fill(.white.opacity(0.07))
            .glassEffect(.regular, in: shape)
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.75), .white.opacity(0.15), .white.opacity(0.4)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.5
                )
            }
            .shadow(color: .black.opacity(0.35), radius: 16, y: 8)
            .frame(height: Self.rowHeight)
            .offset(y: CGFloat(glassRow) * Self.rowHeight)
            .opacity(hovered == nil ? 0 : 1)
            .allowsHitTesting(false)
    }

    private func row(_ episode: MetaVideo, at index: Int) -> some View {
        let isHovered = hovered == episode.id
        return Button { play(episode) } label: {
            HStack(spacing: 20) {
                still(episode, isHovered: isHovered)

                VStack(alignment: .leading, spacing: 6) {
                    Text(heading(episode))
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let overview = episode.overview?.trimmed.nilWhenEmpty {
                        Text(overview)
                            .font(.system(size: 14))
                            .lineSpacing(2)
                            .foregroundStyle(.white.opacity(isHovered ? 0.9 : 0.65))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: 680, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let minutes = episode.episode.flatMap({ runtimes[$0] }) {
                    Text("\(minutes)m")
                        .font(.system(size: 14, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.65))
                }
            }
            .padding(Self.inset)
            .padding(.trailing, 16)
            .frame(height: Self.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            guard inside else { return }
            // Arriving from outside it appears in place; between rows it glides.
            if hovered == nil { glassRow = index }
            withAnimation(.smooth(duration: 0.26)) {
                glassRow = index
                hovered = episode.id
            }
        }
    }

    private func heading(_ episode: MetaVideo) -> String {
        guard let number = episode.episode else { return episode.displayTitle }
        return "\(number). \(episode.title?.trimmed.nilWhenEmpty ?? "Episode \(number)")"
    }

    private func still(_ episode: MetaVideo, isHovered: Bool) -> some View {
        let size = Self.picture
        let url = episode.thumbnail?.trimmed.nilWhenEmpty.flatMap { AddonClient.resolve($0, relativeTo: baseURL) }
        return RemoteImage(url: url) {
            AnyView(
                ZStack {
                    Color.white.opacity(0.05)
                    Image(systemName: "play.rectangle")
                        .font(.system(size: 28))
                        .foregroundStyle(.white.opacity(0.25))
                }
            )
        }
        .frame(width: size.width, height: size.height)
        .scaleEffect(isHovered ? 1.05 : 1)
        .overlay {
            ZStack {
                Color.black.opacity(0.3)
                Image(systemName: "play.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(.white)
            }
            .opacity(isHovered ? 1 : 0)
        }
        .overlay(alignment: .bottomLeading) {
            if let fraction = progress["\(item.type)|\(episode.id)"] {
                ZStack(alignment: .leading) {
                    Rectangle().fill(.black.opacity(0.5))
                    Rectangle().fill(.white).frame(width: size.width * min(max(fraction, 0), 1))
                }
                .frame(height: 4)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Self.curve - Self.inset, style: .continuous))
    }
}
#endif
