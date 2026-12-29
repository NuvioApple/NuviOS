#if os(iOS) || os(macOS) || os(tvOS)
import SwiftUI

/// The trailing tab: who is watching, and everything that belongs to them.
/// The switcher sits at the top because that is what the tab bar's bottom-right
/// control promises when you tap it.
struct ProfileScreen: View {
    @EnvironmentObject private var session: AppSession
    @EnvironmentObject private var theme: ThemeStore
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var membership: MembershipStore
    @ObservedObject private var preRollSettings = PreRollSettings.shared
    @EnvironmentObject private var tmdb: TmdbSettings

    let subtitle: String
    @ObservedObject var model: HomeViewModel

    /// One presentation, not four. SwiftUI honours a single `.sheet` per
    /// view, so stacking one modifier per destination silently loses all but
    /// the last — which is why "Edit profile" opened nothing.
    private enum Destination: Identifiable {
        case editor(Profile?)
        case server
        case auth
        case dashboard

        var id: String {
            switch self {
            case .dashboard: "dashboard"
            case .editor(let profile): "editor-\(profile?.index.description ?? "new")"
            case .server: "server"
            case .auth: "auth"
            }
        }
    }

    @State private var destination: Destination?
    /// Collapsed by default: the key is a fallback, not a setup step.
    @State private var showTmdbKey = false
    /// A title opened from My List, pushed onto this tab's own stack.
    @State private var selected: MetaSelection?
    /// nuvio.tv/account, native, pushed on this tab's stack.
    @State private var showsNuvioAccount = false

    var body: some View {
        NavigationStack {
            ZStack {
                NuvioBackground(intensity: 0.8).ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        switcher
                        myList
                        appearance
                        // tvOS has no WebKit, so YouTube never plays there;
                        // its trailers are Trailerio's direct video files.
                        #if os(iOS) || os(macOS)
                        trailers
                        #else
                        tvTrailers
                        #endif
                        preRoll
                        imports
                        account
                        server
                        #if os(iOS) || os(macOS)
                        updates
                        #endif
                        about
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 72)
                }
            }
            #if !os(tvOS)
            .navigationTitle("Profile")
            #endif
            .scrollEdgeEffectStyle(.soft, for: .top)
            #if !os(tvOS)
            // On tvOS the toolbar pencil floated over the first card; the
            // switcher carries its own Edit button there instead.
            .toolbar {
                ToolbarItem(placement: .platformTopTrailing) {
                    Button("Edit profile", systemImage: "pencil") {
                        destination = .editor(profiles.current)
                    }
                }
            }
            #endif
            .navigationDestination(item: $selected) { TitleDetail(selection: $0) }
            #if os(iOS) || os(macOS)
            .navigationDestination(isPresented: $showsNuvioAccount) { NuvioAccountScreen() }
            #endif
            .sheet(item: $destination) { destination in
                Group {
                    switch destination {
                    case .editor(let profile): ProfileEditor(profile: profile)
                    case .server: ServerView()
                    case .dashboard:
                        #if os(iOS)
                        if let url = session.dashboardURL {
                            // Whatever was changed there is applied on the way out.
                            DashboardBrowser(url: url) { applyDashboardChanges() }
                        }
                        #else
                        EmptyView()
                        #endif
                    // A remote can't type a password comfortably, so the TV
                    // signs in the way it signs in from the welcome screen:
                    // a code on screen and a phone to enter it on.
                    #if os(tvOS)
                    case .auth: SignInView()
                    #else
                    case .auth: AuthScreen()
                    #endif
                    }
                }
                .platformSheetSizing()
            }
        }
    }

    // MARK: Switcher

    private var switcher: some View {
        Section(title: "Who's watching") {
            VStack(alignment: .leading, spacing: 10) {
            if let error = profiles.syncError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 18) {
                    ForEach(profiles.profiles) { profile in
                        // The pencil sits beside the switch button rather than
                        // inside it: any profile can be edited without being
                        // switched to first, and a button nested in a button's
                        // label misbehaves on focus-driven platforms.
                        ZStack(alignment: .topTrailing) {
                            Button {
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                    profiles.select(profile)
                                    library.activate(profile: profile)
                                    PlaybackProgress.activate(profile: profile)
                                }
                            } label: {
                                VStack(spacing: 8) {
                                    ProfileAvatar(
                                        profile: profile,
                                        size: 62,
                                        isActive: profile.index == profiles.currentIndex
                                    )
                                    Text(profile.name)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(
                                            .white.opacity(profile.index == profiles.currentIndex ? 0.95 : 0.55)
                                        )
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                // Wide enough for a name like "George" on a TV.
                                .frame(width: 96)
                            }
                            .buttonStyle(.pressable)
                            #if os(iOS) || os(macOS)
                            .contextMenu {
                                Button("Edit profile", systemImage: "pencil") {
                                    destination = .editor(profile)
                                }
                            }
                            #endif

                            // tvOS drives everything from focus, where a second
                            // button per card is a focus trap; there the toolbar
                            // action stays the way in.
                            #if os(iOS) || os(macOS)
                            Button {
                                destination = .editor(profile)
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.9))
                                    .frame(width: 24, height: 24)
                                    .glassEffect(.regular, in: .circle)
                            }
                            .buttonStyle(.pressable)
                            .accessibilityLabel("Edit \(profile.name)")
                            .offset(x: -2, y: -2)
                            #endif
                        }
                    }

                    if profiles.canAdd {
                        Button {
                            destination = .editor(nil)
                        } label: {
                        VStack(spacing: 8) {
                            Image(systemName: "plus")
                                .font(.system(size: 24, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.8))
                                .frame(width: 62, height: 62)
                                .glassEffect(.regular, in: .circle)

                            Text("Add")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                            .frame(width: 96)
                        }
                        .buttonStyle(.pressable)
                    }
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 2)
            }

            #if os(tvOS)
            Button("Edit profile") { destination = .editor(profiles.current) }
                .buttonStyle(NuvioButtonStyle(kind: .glass, icon: "pencil", compact: true))
                .padding(.vertical, 6)
            #endif

            Text("\(profiles.profiles.count) of \(Profile.maxProfiles) profiles · synced with your account")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.4))
            }
        }
    }

    // MARK: My List

    /// What this profile has saved, on the profile that saved it.
    ///
    /// My List is per-profile — `LibraryStore` is pointed at a new list every
    /// time the active profile changes — so it belongs on the screen that says
    /// who is watching, directly under the switcher that changes whose list
    /// this is.
    private var myList: some View {
        Section(title: "My List") {
            if library.titles.isEmpty {
                Text("Titles you add to My List will appear here.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.5))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    // Eager, not lazy: a lazy row here was skipped by the
                    // focus engine on tvOS, so the posters couldn't be reached.
                    HStack(spacing: Phone.posterSpacing) {
                        ForEach(library.titles) { saved in
                            PosterCard(
                                item: saved.item,
                                addonBaseURL: saved.addonBaseURL,
                                // Smaller than a shelf's artwork: this is a
                                // list inside a settings card, not a row of
                                // the home screen.
                                width: Phone.posterWidth * 0.72
                            ) {
                                selected = MetaSelection(
                                    item: saved.item,
                                    addonBaseURL: saved.addonBaseURL,
                                    related: library.titles.map(\.item)
                                )
                            }
                            #if !os(tvOS)
                            // On tvOS this menu stopped the card taking focus;
                            // the details page's "In My List" removes it there.
                            .contextMenu {
                                Button(
                                    "Remove from My List",
                                    systemImage: "minus.circle",
                                    role: .destructive
                                ) {
                                    library.remove(saved)
                                }
                            }
                            #endif
                        }
                    }
                    .padding(.vertical, 2)
                    #if os(tvOS)
                    .padding(.horizontal, 10)
                    #endif
                }
                // Only as tall as the posters: left to itself the lazy row
                // took the card's offered height and left an empty band.
                .fixedSize(horizontal: false, vertical: true)
                #if os(tvOS)
                // A focused poster grows; let it, rather than clipping its
                // left edge and caption at the row's bounds.
                .scrollClipDisabled()
                #else
                // The card's own padding is the breathing room; the row runs
                // to both edges of it rather than sitting in an inset well.
                .padding(.horizontal, -4)
                #endif
            }
        }
    }

    // MARK: Appearance

    private var availablePalettes: [NuvioPalette] {
        NuvioPalette.available(to: membership.access.entitlements)
    }

    private var appearance: some View {
        Section(title: "Accent") {
            VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(availablePalettes) { option in
                        Button {
                            withAnimation(.easeInOut(duration: 0.25)) { theme.paletteID = option.id }
                        } label: {
                            Circle()
                                .fill(
                                    LinearGradient(
                                        colors: option.accentGradient,
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .frame(width: 44, height: 44)
                                .overlay {
                                    if theme.paletteID == option.id {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 16, weight: .heavy))
                                            .foregroundStyle(option.onAccent)
                                    }
                                }
                                .overlay {
                                    Circle().strokeBorder(
                                        theme.paletteID == option.id
                                            ? Color.white.opacity(0.9)
                                            : Color.white.opacity(0.12),
                                        lineWidth: theme.paletteID == option.id ? 3 : 1
                                    )
                                }
                        }
                        .buttonStyle(.pressable)
                        .accessibilityLabel(option.name)
                    }
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 2)
            }

            if availablePalettes.count < NuvioPalette.all.count {
                Text(
                    membership.isSupporter
                        ? "Some accents are tied to supporter tiers you don't have."
                        : "Gold, Jade, Rose Gold, Arctic Blue and Graphite are Nuvio supporter accents."
                )
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.4))
                .fixedSize(horizontal: false, vertical: true)
            }
            }
        }
    }

    // MARK: Trailers

    #if os(iOS) || os(macOS)
    /// Trailers come from the addon's own metadata and need nothing set up.
    /// The TMDB key is optional extra coverage for addons that don't carry
    /// them, so it sits behind a disclosure rather than in the way.
    private var trailers: some View {
        Section(title: "Trailers") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Play trailers on the home screen", isOn: $tmdb.useTrailers)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .tint(theme.palette.accent)

                #if os(macOS)
                if tmdb.useTrailers {
                    Toggle("Play a clip when hovering a poster", isOn: $tmdb.hoverPreviews)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .tint(theme.palette.accent)
                }
                #endif

                if tmdb.useTrailers {
                    Text("Trailers come from your addons and play on YouTube.")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.4))
                        .fixedSize(horizontal: false, vertical: true)

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { showTmdbKey.toggle() }
                    } label: {
                        Label(
                            "TMDB key (optional)",
                            systemImage: showTmdbKey ? "chevron.down" : "chevron.right"
                        )
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.8))
                    }
                    .buttonStyle(.plain)

                    if showTmdbKey {
                        SecureField("TMDB API key", text: $tmdb.apiKey)
                            .textFieldStyle(.plain)
                            .platformNoAutocapitalization()
                            .autocorrectionDisabled()
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .padding(12)
                            .glassCard(cornerRadius: 14)

                        Text("Only used when an addon doesn't supply a trailer itself, and to sharpen cast photos on the detail page. A free key comes from themoviedb.org → Settings → API.")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.4))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    #endif

    #if os(tvOS)
    /// A Trailerio-style addon supplies direct trailer files, which is what a
    /// TV can play. Focusing a poster starts one, muted, in the card.
    private var tvTrailers: some View {
        Section(title: "Trailers") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Play a trailer in the hero when a title is focused", isOn: $tmdb.focusPreviews)
                    .tint(theme.palette.accent)

                Toggle("Fixed hero on Home, Movies & Series: play the focused poster's trailer", isOn: $tmdb.pinnedHero)
                    .tint(theme.palette.accent)

                Toggle("Play trailer sound (Play/Pause mutes)", isOn: $tmdb.trailerSound)
                    .tint(theme.palette.accent)

                Toggle("Play IMAX trailers when available", isOn: $tmdb.preferIMAX)
                    .tint(theme.palette.accent)

                TextField("Trailer addon address", text: $tmdb.trailerioURL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)

                Text("A Trailerio-style addon supplies the trailer files. Leave it empty to turn trailers off on this TV.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.45))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    #endif

    // MARK: Before the movie

    private var preRoll: some View {
        Section(title: "Before the movie") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Play the NuviOS intro before movies and shows", isOn: $preRollSettings.nuviosIntroEnabled)
                    .tint(theme.palette.accent)
                Toggle("Play trailers before movies", isOn: $preRollSettings.trailersEnabled)
                    .tint(theme.palette.accent)
                if preRollSettings.trailersEnabled {
                    Picker("Trailers", selection: $preRollSettings.trailerCount) {
                        ForEach(1...3, id: \.self) { Text("\($0)").tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                #if !os(macOS) || DEBUG
                Toggle("Play an intro before movies", isOn: $preRollSettings.introEnabled)
                    .tint(theme.palette.accent)
                if preRollSettings.introEnabled {
                    ForEach(PreRollSettings.bundledIntros) { intro in
                        Toggle("\(intro.brand == intro.title ? intro.title : "\(intro.brand) \(intro.title)")", isOn: Binding(
                            get: { preRollSettings.bundledIntroIDs.contains(intro.id) },
                            set: { on in
                                if on { preRollSettings.bundledIntroIDs.insert(intro.id) }
                                else { preRollSettings.bundledIntroIDs.remove(intro.id) }
                            }
                        ))
                        .tint(theme.palette.accent)
                    }
                    TextField("Intro video address (one per line)", text: $preRollSettings.introURLs, axis: .vertical)
                        .autocorrectionDisabled()
                        .platformNoAutocapitalization()
                }
                #endif
                Text("Trailers are for movies and shows opening in the next six months, matched to the genre. Skipped when resuming more than 5 minutes in.")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.45))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.white)
        }
    }

    // MARK: Account

    /// Whatever was changed on the dashboard, applied: profiles first, since
    /// they decide the addon list, then the list, then the shelves.
    private func applyDashboardChanges() {
        Task {
            await profiles.sync(session: session)
            await library.sync(session: session, profile: profiles.current)
            await model.refresh(session: session, profile: profiles.current)
        }
    }

    #if os(iOS) || os(macOS)
    private func openDashboard() {
        #if os(macOS)
        guard let url = session.dashboardURL else { return }
        DashboardBrowser.shared.open(url) { applyDashboardChanges() }
        #else
        destination = .dashboard
        #endif
    }
    #endif

    private var account: some View {
        Section(title: "Account") {
            VStack(alignment: .leading, spacing: 14) {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    // Pulls what was changed elsewhere (the dashboard, another
                    // device): profiles first, since they decide the addon list,
                    // then the list, then the shelves.
                    Button {
                        applyDashboardChanges()
                    } label: {
                        Label(
                            model.isLoading ? "Refreshing…" : "Refresh",
                            systemImage: "arrow.clockwise"
                        )
                    }
                    .buttonStyle(.glass)
                    .disabled(model.isLoading)

                    #if os(iOS) || os(macOS)
                    if case .signedIn = session.state {
                        Button("Manage account", systemImage: "slider.horizontal.3") {
                            showsNuvioAccount = true
                        }
                        .buttonStyle(.glassProminent)
                        .tint(theme.palette.accent)
                    }
                    if session.dashboardURL != nil {
                        Button("Dashboard", systemImage: "safari") { openDashboard() }
                            .buttonStyle(.glass)
                    }
                    #endif

                    if case .signedIn = session.state {
                        Button("Sign out", systemImage: "rectangle.portrait.and.arrow.right") {
                            session.signOut()
                        }
                        .buttonStyle(.glass)
                    } else {
                        Button("Sign in", systemImage: "person.crop.circle") {
                            destination = .auth
                        }
                        .buttonStyle(.glassProminent)
                        .tint(theme.palette.accent)
                    }
                }
            }
        }
    }

    // MARK: Imports

    private var imports: some View {
        Section(title: "Import a link") {
            ImportedLinksControls(profileID: profiles.current.effectiveAddonProfileID) {
                applyDashboardChanges()
            }
        }
    }

    // MARK: Server

    private var server: some View {
        Section(title: "Server") {
            VStack(alignment: .leading, spacing: 14) {
                Text(session.backendDisplayName)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)

                Button("Change server", systemImage: "server.rack") { destination = .server }
                    .buttonStyle(.glass)
            }
        }
    }

    #if os(iOS) || os(macOS)
    /// Two different things under one heading. The Mac installs its own
    /// updates with Sparkle; a sideloaded iPhone or iPad can only be told that
    /// a newer release exists and sent to it. The TV is missing here on
    /// purpose — it has no browser, so its version of this is a QR code.
    private var updates: some View {
        Section(title: "Updates") {
            #if os(macOS)
            SoftwareUpdateControls()
            #else
            ReleaseUpdateControls()
            #endif
        }
    }
    #endif

    private var about: some View {
        Text("Unofficial Apple client · not affiliated with NuvioMedia")
            .font(.caption)
            .foregroundStyle(.white.opacity(0.35))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
    }

    /// A titled block on a glass panel.
    private struct Section<Content: View>: View {
        let title: String
        @ViewBuilder var content: () -> Content

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.white)

                content()
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(cornerRadius: 22)
            #if os(tvOS)
            // Each card is one stop for Up/Down. Without this the remote only
            // moves straight down, so from "Add" it skipped past a My List
            // poster that sits further left.
            .focusSection()
            #endif
        }
    }
}

// MARK: - Editor

/// Creates a profile, or edits (and can delete) an existing one. Mirrors the
/// fields Android's profile editor writes: a name, one of the shared avatar
/// colours, and — for non-primary profiles — whether it borrows the primary
/// profile's addons and plugins instead of keeping its own.
private struct ProfileEditor: View {
    /// `nil` when adding.
    let profile: Profile?

    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var session: AppSession
    @Environment(\.dismiss) private var dismiss

    @ObservedObject private var avatars = AvatarCatalog.shared

    @State private var name: String
    @State private var colorHex: String
    @State private var avatarID: String?
    /// Set when the chosen avatar is supporter artwork hosted at an absolute
    /// URL. Stored on the profile so the choice survives on devices that have
    /// no supporter catalog of their own.
    /// The avatar's image URL, as editable text. Clicking artwork in the grid
    /// fills this in; it can also be typed or pasted directly. Stored on the
    /// profile as `avatar_url`, which the backend prefers over `avatar_id`, so
    /// whatever ends up here is what every device and the site will show.
    @State private var avatarURLText: String
    #if os(iOS) || os(macOS)
    @State private var isBrowsingAvatars = false
    #endif
    @State private var category: String?
    @State private var usesPrimaryAddons: Bool
    @State private var usesPrimaryPlugins: Bool
    @State private var isSaving = false

    init(profile: Profile?) {
        self.profile = profile
        _name = State(initialValue: profile?.name ?? "")
        _colorHex = State(initialValue: profile?.avatarColorHex ?? Profile.avatarColors[1])
        _avatarID = State(initialValue: profile?.avatarID)
        _avatarURLText = State(initialValue: profile?.avatarURL ?? "")
        _usesPrimaryAddons = State(initialValue: profile?.usesPrimaryAddons ?? false)
        _usesPrimaryPlugins = State(initialValue: profile?.usesPrimaryPlugins ?? false)
    }

    /// `true` while creating, when the new profile cannot be primary.
    private var isPrimary: Bool { profile?.isPrimary ?? false }

    /// What gets saved: blank means "no custom URL", not an empty one.
    private var avatarURL: String? {
        let trimmed = avatarURLText.trimmed
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Only absolute http(s) URLs can be fetched by the other clients, so a
    /// half-typed value is called out rather than silently saved.
    private var isAvatarURLValid: Bool {
        guard let avatarURL else { return true }
        guard avatarURL.hasPrefix("http://") || avatarURL.hasPrefix("https://") else { return false }
        return URL(string: avatarURL) != nil
    }

    /// The live preview, so choices are visible before they are saved.
    private var preview: Profile {
        Profile(
            index: profile?.index ?? 2,
            name: name.trimmed.isEmpty ? "New profile" : name.trimmed,
            avatarColorHex: colorHex,
            usesPrimaryAddons: usesPrimaryAddons,
            usesPrimaryPlugins: usesPrimaryPlugins,
            avatarID: avatarID,
            avatarURL: isAvatarURLValid ? avatarURL : nil
        )
    }

    var body: some View {
        NavigationStack {
            ZStack {
                NuvioBackground(intensity: 0.7).ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 24) {
                        ProfileAvatar(profile: preview, size: 108, isActive: true)
                            .padding(.top, 12)

                        TextField("Name", text: $name)
                            .textFieldStyle(.plain)
                            .font(.title3.weight(.medium))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white)
                            .padding(14)
                            .glassCard(cornerRadius: 16)

                        avatarPicker

                        customURLField

                        colorPicker

                        if !isPrimary {
                            sharing
                        }

                        if let profile, !profile.isPrimary {
                            Button("Delete profile", systemImage: "trash", role: .destructive) {
                                Task {
                                    await profiles.remove(profile, session: session)
                                    dismiss()
                                }
                            }
                            .buttonStyle(.glass)
                            .padding(.top, 4)
                        }
                    }
                    .padding(20)
                }
            }
            .navigationTitle(profile == nil ? "New profile" : "Edit profile")
            .platformInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }
                        .disabled(isSaving || !isAvatarURLValid)
                }
            }
        }
    }

    /// The account's own avatars, straight from the backend's catalogue —
    /// the same faces the Android client offers, so a profile looks the same
    /// on every device. Picking one also adopts the colour the backend pairs
    /// with that artwork, which is what upstream writes to `avatar_color_hex`.
    @ViewBuilder
    private var avatarPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Avatar")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.7))
                .frame(maxWidth: .infinity, alignment: .leading)

            if avatars.allItems.isEmpty {
                Text(
                    avatars.isLoading
                        ? "Loading avatars…"
                        : "Your server didn't return an avatar catalogue."
                )
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.45))
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        CategoryChip(label: "All", isOn: category == nil) { category = nil }
                        ForEach(avatars.categories, id: \.self) { name in
                            CategoryChip(
                                label: name.capitalized,
                                isOn: category?.caseInsensitiveCompare(name) == .orderedSame
                            ) { category = name }
                        }
                    }
                    .padding(.horizontal, 2)
                }

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 66), spacing: 14)],
                    spacing: 14
                ) {
                    ForEach(avatars.items(in: category)) { avatar in
                        Button {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) {
                                avatarID = avatar.id
                                // Supporter artwork syncs by URL; the public
                                // catalog syncs by id, and must clear any URL
                                // left over from a previous choice or it would
                                // keep winning over the new one.
                                avatarURLText = avatar.syncableImageURL ?? ""
                                if let bg = avatar.bgColor, Color(hex: bg) != nil {
                                    colorHex = bg
                                }
                            }
                        } label: {
                            AvatarThumbnail(
                                item: avatar,
                                size: 66,
                                isSelected: avatarID == avatar.id
                            )
                        }
                        .buttonStyle(.pressable)
                    }
                }

                if avatarID != nil || avatarURL != nil {
                    Button("Use initials instead", systemImage: "textformat") {
                        withAnimation {
                            avatarID = nil
                            avatarURLText = ""
                        }
                    }
                    .font(.footnote.weight(.semibold))
                    .tint(.white.opacity(0.55))
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(cornerRadius: 20)
    }

    /// The image URL behind the avatar, editable directly.
    ///
    /// Clicking artwork above fills this in, and anything pasted here works the
    /// same way — the profile stores the URL rather than a catalog id, so it
    /// resolves on devices that have no catalog entry for it.
    private var customURLField: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Custom image URL")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.7))
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 10) {
                TextField("https://…", text: $avatarURLText)
                    .textFieldStyle(.plain)
                    .font(.footnote)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    #endif

                if !avatarURLText.isEmpty {
                    Button {
                        withAnimation { avatarURLText = "" }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.white.opacity(0.4))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear image URL")
                }
            }
            .padding(12)
            .glassCard(cornerRadius: 14)

            #if os(iOS) || os(macOS)
            // Typing a URL with a remote or an on-screen keyboard is the worst
            // part of this screen, so the gallery can be browsed in place and
            // the link picked by tapping the picture itself.
            Button("Browse avatars", systemImage: "safari") {
                isBrowsingAvatars = true
            }
            .buttonStyle(.glass)
            .font(.footnote.weight(.semibold))
            #endif

            Text(
                isAvatarURLValid
                    ? "Paste a link to an image, or pick one above. Syncs to every device."
                    : "Needs to start with http:// or https://"
            )
            .font(.caption2)
            .foregroundStyle(
                isAvatarURLValid ? .white.opacity(0.4) : Color.orange.opacity(0.9)
            )
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(cornerRadius: 20)
        #if os(iOS) || os(macOS)
        .sheet(isPresented: $isBrowsingAvatars) {
            AvatarBrowser { picked in
                avatarURLText = picked
            }
            .platformSheetSizing()
        }
        #endif
    }

    private var colorPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Avatar colour")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.7))
                .frame(maxWidth: .infinity, alignment: .leading)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(Profile.avatarColors, id: \.self) { hex in
                        Button { colorHex = hex } label: {
                            Circle()
                                .fill(Color(hex: hex) ?? Profile.fallbackTint)
                                .frame(width: 40, height: 40)
                                .overlay {
                                    Circle().strokeBorder(
                                        colorHex == hex ? Color.white : Color.white.opacity(0.15),
                                        lineWidth: colorHex == hex ? 3 : 1
                                    )
                                }
                        }
                        .buttonStyle(.pressable)
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 2)
            }
        }
    }

    /// Non-primary profiles can share the primary's addons and plugins rather
    /// than curating their own — the same two flags the backend stores.
    private var sharing: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Use primary profile's addons", isOn: $usesPrimaryAddons)
            Toggle("Use primary profile's plugins", isOn: $usesPrimaryPlugins)
        }
        .font(.subheadline)
        .foregroundStyle(.white)
        .tint(preview.tint)
        .padding(16)
        .glassCard(cornerRadius: 18)
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }

        if var existing = profile {
            existing.name = name.trimmed.isEmpty ? existing.name : name.trimmed
            existing.avatarColorHex = colorHex
            existing.avatarID = avatarID
            existing.avatarURL = avatarURL
            if !existing.isPrimary {
                existing.usesPrimaryAddons = usesPrimaryAddons
                existing.usesPrimaryPlugins = usesPrimaryPlugins
            }
            await profiles.update(existing, session: session)
        } else if let created = await profiles.add(
            name: name,
            colorHex: colorHex,
            avatarID: avatarID,
            avatarURL: avatarURL,
            usesPrimaryAddons: usesPrimaryAddons,
            usesPrimaryPlugins: usesPrimaryPlugins,
            session: session
        ) {
            profiles.select(created)
        }
        dismiss()
    }
}

/// A pill that filters the avatar grid by category.
private struct CategoryChip: View {
    @Environment(\.palette) private var palette
    let label: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(isOn ? palette.onAccent : .white.opacity(0.8))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassPill(tint: isOn ? palette.accent : nil)
        }
        .buttonStyle(.pressable)
    }
}
#endif
