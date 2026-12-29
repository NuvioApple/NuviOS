import SwiftUI

/// Links pasted into the app: a collection file (`nuvio.json`) or an addon's
/// manifest. They are kept on this device, per profile, and layered over what
/// the account holds — nothing is written back to the account, so importing can
/// never overwrite the collections made elsewhere.
enum ImportedLinks {
    enum Kind: String, Codable { case collection, addon, playlist }

    struct Link: Codable, Identifiable, Equatable {
        let url: String
        let kind: Kind
        let title: String
        /// The collection file as last downloaded, so the shelf survives the
        /// host being unreachable.
        var cached: Data?
        var id: String { url }
    }

    enum Failure: LocalizedError {
        case address, unreachable, unrecognised

        var errorDescription: String? {
            switch self {
            case .address: "That isn't a web address."
            case .unreachable: "Couldn't download that link."
            case .unrecognised: "That link isn't a collection, an addon or a playlist."
            }
        }
    }

    private static func key(_ profileID: Int) -> String { "importedLinks.\(profileID)" }

    static func links(profileID: Int) -> [Link] {
        guard let data = UserDefaults.standard.data(forKey: key(profileID)) else { return [] }
        return (try? JSONDecoder().decode([Link].self, from: data)) ?? []
    }

    private static func save(_ links: [Link], profileID: Int) {
        UserDefaults.standard.set(try? JSONEncoder().encode(links), forKey: key(profileID))
    }

    static func remove(_ link: Link, profileID: Int) {
        save(links(profileID: profileID).filter { $0.url != link.url }, profileID: profileID)
    }

    /// Downloads a pasted link, works out which kind it is, and keeps it.
    static func add(_ text: String, profileID: Int) async throws -> Link {
        var address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.lowercased().hasPrefix("stremio://") {
            address = "https://" + address.dropFirst("stremio://".count)
        }
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased()) else {
            throw Failure.address
        }
        let data = try await download(url)

        let link: Link
        let collections = MediaCollection.decodeList(from: data)
        if isPlaylist(data) {
            // Not cached here: a channel list can run to megabytes.
            link = Link(url: address, kind: .playlist,
                        title: url.deletingPathExtension().lastPathComponent + " (" + (url.host ?? "playlist") + ")")
        } else if !collections.isEmpty {
            link = Link(url: address, kind: .collection,
                        title: collections.map(\.title).joined(separator: ", "), cached: data)
        } else if let manifest = try? JSONDecoder().decode(AddonManifest.self, from: data) {
            link = Link(url: AddonClient.canonicalize(address), kind: .addon, title: manifest.name)
        } else {
            throw Failure.unrecognised
        }

        save(links(profileID: profileID).filter { $0.url != link.url } + [link], profileID: profileID)
        return link
    }

    /// A channel list, as opposed to the `.m3u8` of a single stream, whose
    /// `#EXT-X-` tags a list of channels never carries.
    private static func isPlaylist(_ data: Data) -> Bool {
        let text = String(decoding: data, as: UTF8.self)
        return text.contains("#EXTINF") && !text.contains("#EXT-X-")
    }

    static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { throw Failure.unreachable }
        return data
    }

    /// Every imported collection, fresh where the host answers.
    static func collections(profileID: Int) async -> [MediaCollection] {
        var result: [MediaCollection] = []
        for link in links(profileID: profileID) where link.kind == .collection {
            var data = link.cached
            if let url = URL(string: link.url), let fresh = try? await download(url),
               !MediaCollection.decodeList(from: fresh).isEmpty {
                data = fresh
                var all = links(profileID: profileID)
                if let index = all.firstIndex(where: { $0.url == link.url }) {
                    all[index].cached = fresh
                    save(all, profileID: profileID)
                }
            }
            if let data { result += MediaCollection.decodeList(from: data) }
        }
        return result
    }

    /// A collection names the addons it needs only by id. When the site that
    /// serves the collection is also that addon, install it, so the folders
    /// aren't hidden for want of a second link.
    static func installHostedAddons(profileID: Int) async {
        for link in links(profileID: profileID) where link.kind == .collection {
            guard let data = link.cached,
                  var parts = URLComponents(string: link.url) else { continue }
            parts.path = ""
            parts.query = nil
            parts.fragment = nil
            guard let root = parts.string else { continue }
            // Already have an addon from this host, configured or not.
            if links(profileID: profileID).contains(where: { $0.kind == .addon && $0.url.hasPrefix(root) }) { continue }

            let needed = Set(MediaCollection.decodeList(from: data)
                .flatMap(\.folders)
                .flatMap(\.addonSources)
                .compactMap { $0.addonCatalog?.addonID })
            guard let url = URL(string: root + "/manifest.json"),
                  let manifestData = try? await download(url),
                  let manifest = try? JSONDecoder().decode(AddonManifest.self, from: manifestData),
                  needed.contains(manifest.id)
            else { continue }

            save(links(profileID: profileID) + [Link(url: root, kind: .addon, title: manifest.name)],
                 profileID: profileID)
        }
    }

    /// The account's addons plus the imported ones. A configured addon replaces
    /// the same host's bare, unconfigured install.
    static func merging(into urls: [String], profileID: Int) -> [String] {
        let imported = links(profileID: profileID).filter { $0.kind == .addon }.map(\.url)
        guard !imported.isEmpty else { return urls }
        let replaced = Set(imported.compactMap { value -> String? in
            guard let parts = URLComponents(string: value), let scheme = parts.scheme,
                  let host = parts.host, !parts.path.isEmpty else { return nil }
            return "\(scheme)://\(host)"
        })
        let kept = urls.filter { !replaced.contains($0) && !imported.contains($0) }
        return kept + imported.filter { !replaced.contains($0) }
    }
}

/// The settings card: paste a link, see what has been imported, remove it.
struct ImportedLinksControls: View {
    let profileID: Int
    /// Reloads the home screen after the list changes.
    let onChange: () -> Void

    @State private var text = ""
    @State private var links: [ImportedLinks.Link] = []
    @State private var message: String?
    @State private var isAdding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Paste a collection, addon or M3U playlist link. It stays on this device, for this profile.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                TextField("https://…", text: $text)
                    .platformNoAutocapitalization()
                    .autocorrectionDisabled()
                    .onSubmit(add)
                Button(isAdding ? "Adding…" : "Add", systemImage: "plus", action: add)
                    .buttonStyle(.glass)
                    .disabled(isAdding || text.trimmed.isEmpty)
            }

            if let message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(links) { link in
                HStack(spacing: 10) {
                    Label(link.title, systemImage: link.kind == .collection ? "square.stack"
                          : link.kind == .addon ? "puzzlepiece.extension" : "list.and.film")
                        .foregroundStyle(.white)
                    Spacer()
                    Button("Remove", systemImage: "trash") {
                        ImportedLinks.remove(link, profileID: profileID)
                        links = ImportedLinks.links(profileID: profileID)
                        onChange()
                    }
                    .buttonStyle(.glass)
                }
            }
        }
        .task(id: profileID) { links = ImportedLinks.links(profileID: profileID) }
    }

    private func add() {
        guard !isAdding, !text.trimmed.isEmpty else { return }
        isAdding = true
        message = nil
        Task {
            defer { isAdding = false }
            do {
                let link = try await ImportedLinks.add(text, profileID: profileID)
                links = ImportedLinks.links(profileID: profileID)
                text = ""
                message = switch link.kind {
                case .collection: "Added \(link.title). Find it on Home and under Live → Sports."
                case .addon: "Added the \(link.title) addon."
                case .playlist: "Added \(link.title). Its channels are on the Live page."
                }
                onChange()
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
