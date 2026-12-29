import SwiftUI

// The cast. On the television: a button beside My List, the full cast behind
// it, and each person's films and series behind them. The Mac has the same,
// its button being one of the title page's `GlidingActions`, and also reaches
// a person from the faces on the page, which is the phone's only way.

#if !os(iOS)
/// Where the cast button leads.
enum CastRoute: Identifiable, Hashable {
    case everyone
    case person(CastMember)

    var id: String {
        switch self {
        case .everyone: "everyone"
        case .person(let member): "person|\(member.id)"
        }
    }
}

#endif

/// One face in a circle, or the person's initials where there is no photo.
struct CastFace: View {
    @Environment(\.palette) private var palette
    let member: CastMember
    let size: CGFloat

    private var monogram: some View {
        Text(member.name.split(separator: " ").prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased())
            .font(.system(size: size * 0.34, weight: .bold))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: size, height: size)
            .background(
                LinearGradient(
                    colors: [palette.accent.opacity(0.35), palette.accentVariant.opacity(0.2)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            // Solid underneath: stacked faces must not show through each other.
            .background(Color(white: 0.2))
    }

    var body: some View {
        Group {
            // `AsyncImage(url: nil)` never fails, so no photo at all has to be
            // handled up front.
            if let url = member.profileURL {
                RemoteImage(url: url, contentMode: .fill) { AnyView(monogram) }
                    .frame(width: size, height: size)
                    .background(Color(white: 0.2))
            } else {
                monogram
            }
        }
        .clipShape(Circle())
    }
}

#if os(tvOS)
/// "Dwayne Johnson +5", with the faces stacked like coins: the lead's in full,
/// the rest tucked behind it to the right. Click opens the whole cast; hold
/// offers the same few people by name.
struct CastButton: View {
    let people: [CastMember]
    /// The row's highlight is on this button.
    let isHighlighted: Bool
    let open: (CastRoute) -> Void

    private static let stackSize = 6
    private static let face: CGFloat = 48
    private static let step: CGFloat = 20

    /// Menus only take ready-made images, so the photos are fetched for them.
    @State private var menuFaces: [Int: UIImage] = [:]

    private var stack: [CastMember] { Array(people.prefix(Self.stackSize)) }

    var body: some View {
        // Read here, not only inside the menu: the menu is built once, and
        // wouldn't pick the photos up when they arrive.
        let faces = menuFaces

        Button { open(.everyone) } label: {
            HStack(spacing: 14) {
                HStack(spacing: Self.step - Self.face) {
                    ForEach(Array(stack.enumerated()), id: \.element.id) { index, member in
                        CastFace(member: member, size: Self.face)
                            .overlay(Circle().strokeBorder(.black.opacity(0.55), lineWidth: 2))
                            .zIndex(Double(-index))
                    }
                }
                // Faces are taller than the text; the button keeps the height
                // of the ones beside it.
                .padding(.vertical, -12)
                .padding(.leading, -14)

                Text(stack.first?.name ?? "Cast")
                    .lineLimit(1)
                if stack.count > 1 {
                    Text("+\(stack.count - 1)").opacity(0.65)
                }
            }
        }
        .buttonStyle(NuvioButtonStyle(kind: .glass, sharedHighlight: isHighlighted))
        .contextMenu {
            ForEach(stack) { member in
                Button { open(.person(member)) } label: {
                    Label {
                        Text(member.name)
                    } icon: {
                        faces[member.id].map { Image(uiImage: $0) } ?? Image(systemName: "person.crop.circle")
                    }
                }
            }
        }
        .accessibilityLabel("Cast: \(stack.first?.name ?? "") and \(max(stack.count - 1, 0)) others")
        .task(id: stack.map(\.id)) { await loadMenuFaces() }
    }

    private func loadMenuFaces() async {
        for member in stack where menuFaces[member.id] == nil {
            guard let url = member.profileURL,
                  let (data, _) = try? await URLSession.shared.data(from: url),
                  let photo = UIImage(data: data), photo.size.width > 0 else { continue }
            let side: CGFloat = 56
            menuFaces[member.id] = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
                UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: side, height: side)).addClip()
                // Fill the circle, keeping the top of a portrait: the face.
                let scale = max(side / photo.size.width, side / photo.size.height)
                let size = CGSize(width: photo.size.width * scale, height: photo.size.height * scale)
                photo.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) * 0.3, width: size.width, height: size.height))
            }.withRenderingMode(.alwaysOriginal)
        }
    }
}

#endif

#if !os(iOS)
/// Everyone in a title.
struct CastListScreen: View {
    let title: String
    let people: [CastMember]

    @State private var selected: CastMember?

    #if os(tvOS)
    private let titleSize: CGFloat = 54
    private let subtitleSize: CGFloat = 27
    private let sidePadding: CGFloat = 92
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 30, alignment: .top), count: 6)
    #else
    private var titleSize: CGFloat { (24 * Phone.scale).rounded() }
    private let subtitleSize: CGFloat = 15
    private var sidePadding: CGFloat { Phone.pagePadding }
    private let columns = [GridItem(.adaptive(minimum: 140, maximum: 190), spacing: 20, alignment: .top)]
    #endif

    var body: some View {
        ZStack {
            NuvioBackground(intensity: 0.7)

            ScrollView {
                VStack(alignment: .leading, spacing: titleSize * 0.8) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Cast").font(.system(size: titleSize, weight: .bold)).foregroundStyle(.white)
                        Text(title).font(.system(size: subtitleSize)).foregroundStyle(.white.opacity(0.6))
                    }

                    LazyVGrid(columns: columns, spacing: titleSize * 0.9) {
                        ForEach(people) { member in
                            Button { selected = member } label: { CastCell(member: member) }
                                #if os(tvOS)
                                .buttonStyle(BarePlatterStyle())
                                #else
                                .buttonStyle(.pressable)
                                #endif
                        }
                    }
                }
                .padding(.horizontal, sidePadding)
                .padding(.vertical, 40)
            }
            #if os(tvOS)
            .scrollClipDisabled()
            #else
            .withoutTopBarBlur()
            #endif
        }
        #if os(macOS)
        .navigationTitle("")
        #endif
        .navigationDestination(item: $selected) { PersonScreen(member: $0) }
    }
}

#endif

/// A face with a name and a role under it.
struct CastCell: View {
    let member: CastMember

    #if os(tvOS)
    private let face: CGFloat = 190
    private let nameSize: CGFloat = 23
    private let characterSize: CGFloat = 20
    private let ring: CGFloat = 5
    /// In a row, where nothing else sets how wide a name can be.
    static let width: CGFloat = 230
    #else
    #if os(macOS)
    private let face: CGFloat = 112
    private let nameSize: CGFloat = 14
    static let width: CGFloat = 140
    #else
    private let face: CGFloat = 76
    private let nameSize: CGFloat = 13
    static let width: CGFloat = 96
    #endif
    private var characterSize: CGFloat { nameSize - 1 }
    private let ring: CGFloat = 2
    @State private var isHovered = false
    #endif

    var body: some View {
        #if os(tvOS)
        FocusReader { isFocused in cell(isLifted: isFocused) }
        #else
        cell(isLifted: isHovered)
            .contentShape(.rect)
            .onHover { isHovered = $0 }
        #endif
    }

    private func cell(isLifted: Bool) -> some View {
        VStack(spacing: face * 0.075) {
            CastFace(member: member, size: face)
                .overlay(Circle().strokeBorder(.white.opacity(isLifted ? 1 : 0.16), lineWidth: isLifted ? ring : 1))
                .scaleEffect(isLifted ? 1.08 : 1)

            VStack(spacing: 4) {
                Text(member.name)
                    .font(.system(size: nameSize, weight: .semibold))
                    .foregroundStyle(.white.opacity(isLifted ? 1 : 0.85))
                if let character = member.character?.nilWhenEmpty {
                    Text(character)
                        .font(.system(size: characterSize))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .lineLimit(2)
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .animation(.easeOut(duration: 0.15), value: isLifted)
    }
}

/// A person's films and series, newest first.
struct PersonScreen: View {
    let member: CastMember

    @EnvironmentObject private var tmdb: TmdbSettings
    @State private var works: [TmdbHit] = []
    @State private var isLoading = true
    @FocusState private var focused: String?
    @State private var selected: MetaSelection?
    @State private var opening: String?
    @State private var unavailable: String?

    /// Titles found through TMDB carry IMDb ids, which Cinemeta answers for.
    private static let metaBaseURL = "https://v3-cinemeta.strem.io"

    #if os(tvOS)
    private let faceSize: CGFloat = 190
    private let nameSize: CGFloat = 54
    private let summarySize: CGFloat = 27
    private let noticeSize: CGFloat = 25
    private var sidePadding: CGFloat { 92 }
    #else
    private var faceSize: CGFloat { (84 * Phone.scale).rounded() }
    private var nameSize: CGFloat { (24 * Phone.scale).rounded() }
    private let summarySize: CGFloat = 15
    private let noticeSize: CGFloat = 15
    private var sidePadding: CGFloat { Phone.pagePadding }
    #endif

    var body: some View {
        ZStack {
            NuvioBackground(intensity: 0.7)

            ScrollView {
                VStack(alignment: .leading, spacing: faceSize * 0.23) {
                    HStack(spacing: faceSize * 0.19) {
                        CastFace(member: member, size: faceSize)
                        VStack(alignment: .leading, spacing: 8) {
                            Text(member.name).font(.system(size: nameSize, weight: .bold)).foregroundStyle(.white)
                            Text(summary).font(.system(size: summarySize)).foregroundStyle(.white.opacity(0.6))
                        }
                    }

                    if !works.isEmpty {
                        LazyVGrid(
                            columns: [GridItem(
                                .adaptive(minimum: Phone.posterWidth, maximum: Phone.posterWidth + Phone.posterSpacing),
                                spacing: Phone.posterSpacing
                            )],
                            spacing: Phone.posterSpacing * 1.5
                        ) {
                            ForEach(works) { work in
                                PosterCard(item: work.preview, addonBaseURL: Self.metaBaseURL) { open(work) }
                                    .focused($focused, equals: work.id)
                                    .opacity(opening == work.id ? 0.5 : 1)
                            }
                        }
                    } else if isLoading {
                        // Holds the focus, which would otherwise go up to the
                        // tab bar and stay there.
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 120)
                            #if os(tvOS)
                            .focusable()
                            #endif
                            .focused($focused, equals: "loading")
                    }
                }
                .padding(.horizontal, sidePadding)
                .padding(.vertical, faceSize * 0.21)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            #if os(macOS)
            .withoutTopBarBlur()
            #endif
            #if os(tvOS)
            .scrollClipDisabled()
            #endif
        }
        #if !os(tvOS)
        .navigationTitle("")
        #endif
        .navigationDestination(item: $selected) { TitleDetail(selection: $0) }
        .overlay(alignment: .bottom) {
            if let unavailable {
                Text("Couldn’t open “\(unavailable)”. Try again in a moment.")
                    .font(.system(size: noticeSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, noticeSize * 1.4)
                    .padding(.vertical, noticeSize * 0.8)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, 40)
                    .transition(.opacity)
                    .task(id: unavailable) {
                        try? await Task.sleep(for: .seconds(4))
                        if !Task.isCancelled { withAnimation { self.unavailable = nil } }
                    }
            }
        }
        .task {
            guard isLoading else { return }
            focused = "loading"
            let key = tmdb.effectiveAPIKey
            // A screenful at a time, so a long career doesn't hold up the page.
            var rest = await TmdbSearch.shared.filmography(of: member, key: key)[...]
            while !rest.isEmpty, !Task.isCancelled {
                let ready = await TmdbSearch.shared.openable(Array(rest.prefix(18)), key: key)
                rest = rest.dropFirst(18)
                let isFirst = works.isEmpty
                works += ready
                if isFirst, let first = ready.first {
                    try? await Task.sleep(for: .milliseconds(100))
                    focused = first.id
                }
            }
            if !Task.isCancelled { isLoading = false }
        }
    }

    private var summary: String {
        if isLoading { return "Films and series" }
        guard !works.isEmpty else { return "No films or series found." }
        let films = works.count { $0.kind == .movie }
        let series = works.count - films
        return [
            films > 0 ? "\(films) film\(films == 1 ? "" : "s")" : nil,
            series > 0 ? "\(series) series" : nil,
        ].compactMap { $0 }.joined(separator: " · ")
    }

    private func open(_ work: TmdbHit) {
        guard opening == nil else { return }
        opening = work.id
        Task {
            let item = await TmdbSearch.shared.metaItem(for: work, key: tmdb.effectiveAPIKey)
            opening = nil
            if let item {
                selected = MetaSelection(item: item, addonBaseURL: Self.metaBaseURL)
            } else {
                withAnimation { unavailable = work.name }
            }
        }
    }
}

private extension TmdbHit {
    /// Enough to draw a poster with. The real id is only looked up on opening.
    var preview: MetaItem {
        MetaItem(
            id: id,
            type: kind == .tv ? "series" : "movie",
            name: name,
            poster: poster.map { "https://image.tmdb.org/t/p/w500" + $0 },
            releaseInfo: year
        )
    }
}
