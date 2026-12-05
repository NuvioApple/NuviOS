import Foundation

/// Asks a debrid service for a download, and hands back an address minted a
/// moment ago rather than one somebody else was given an hour ago.
///
/// Both services take the same three steps under different names: hand over the
/// magnet, read back what is inside it, then ask for a link to the one file
/// being played. Both are asked with the account's own key — see
/// `DebridCredentials` — and both are asked at the moment of playing, never in
/// advance, because an address minted early is an address already ageing.
enum DebridResolver {
    /// Mints a playable address for `resolve`, or explains why it couldn't.
    static func resolve(
        _ resolve: StreamClientResolve,
        season: Int?,
        episode: Int?
    ) async -> DebridResolveResult {
        guard resolve.isResolvable, let service = resolve.debridService else { return .unavailable }
        guard let key = await DebridCredentials.shared.key(for: service) else { return .missingKey }
        guard let magnet = resolve.magnet else { return .unavailable }

        switch service {
        case .realDebrid:
            return await RealDebridResolver.resolve(resolve, magnet: magnet, key: key, season: season, episode: episode)
        case .torbox:
            return await TorboxResolver.resolve(resolve, magnet: magnet, key: key, season: season, episode: episode)
        }
    }

    /// A service is asked at most this long for one step. Generous next to the
    /// link check, because this is the request that produces the picture — but
    /// bounded, because a viewer is watching a spinner throughout.
    static let stepTimeout: Double = 20

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = stepTimeout
        configuration.timeoutIntervalForResource = 45
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: configuration)
    }()

    /// One request, decoded. Returns the status alongside the body so each
    /// service can read its own meaning into a code.
    static func send<T: Decodable>(
        _ request: URLRequest,
        as type: T.Type
    ) async -> (status: Int, value: T?) {
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (status, try? JSONDecoder().decode(T.self, from: data))
        } catch {
            return (0, nil)
        }
    }

    /// A request with no body worth decoding.
    @discardableResult
    static func send(_ request: URLRequest) async -> Int {
        do {
            let (_, response) = try await session.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            return 0
        }
    }

    static func form(_ fields: [String: String]) -> Data {
        fields
            .map { "\(escape($0.key))=\(escape($0.value))" }
            .joined(separator: "&")
            .data(using: .utf8) ?? Data()
    }

    private static func escape(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

// MARK: - Real-Debrid

/// `https://api.real-debrid.com/rest/1.0/`, keyed by a bearer token.
///
/// Four steps, and the last one is the point: `unrestrict/link` turns the
/// account's copy of the file into a download address, and does so afresh every
/// time it is called. The torrent added along the way is deleted again unless
/// the walk succeeded, so a failed attempt leaves nothing behind in the
/// account's torrent list.
enum RealDebridResolver {
    private static let base = "https://api.real-debrid.com/rest/1.0"

    static func resolve(
        _ resolve: StreamClientResolve,
        magnet: String,
        key: String,
        season: Int?,
        episode: Int?
    ) async -> DebridResolveResult {
        let added = await DebridResolver.send(
            post("torrents/addMagnet", key: key, fields: ["magnet": magnet]),
            as: AddTorrent.self
        )
        guard let torrentID = added.value?.id?.nilWhenEmpty, (200..<300).contains(added.status) else {
            return added.status == 401 || added.status == 403 ? .failed : .unavailable
        }

        var succeeded = false
        defer {
            if !succeeded {
                Task { await DebridResolver.send(delete("torrents/delete/\(torrentID)", key: key)) }
            }
        }

        let before = await DebridResolver.send(get("torrents/info/\(torrentID)", key: key), as: TorrentInfo.self)
        guard let files = before.value?.files, !files.isEmpty else { return .unavailable }

        guard let file = DebridFileSelection.select(
            from: files.map { DebridFile(id: $0.id, name: $0.displayName, bytes: $0.bytes ?? 0, isVideo: nil) },
            resolve: resolve,
            season: season,
            episode: episode
        ), let fileID = file.id else { return .unavailable }

        // 202 means the selection was accepted and is being acted on, which is
        // as good as 200 here.
        let selected = await DebridResolver.send(
            post("torrents/selectFiles/\(torrentID)", key: key, fields: ["files": String(fileID)])
        )
        guard (200..<300).contains(selected) || selected == 202 else { return .unavailable }

        let after = await DebridResolver.send(get("torrents/info/\(torrentID)", key: key), as: TorrentInfo.self)
        // Anything short of `downloaded` means the account does not actually
        // hold this yet, whatever the addon advertised.
        guard after.value?.status?.lowercased() == "downloaded" else { return .notCached }
        guard let link = after.value?.links?.first(where: { !$0.isEmpty }) else { return .unavailable }

        let unrestricted = await DebridResolver.send(
            post("unrestrict/link", key: key, fields: ["link": link]),
            as: Unrestricted.self
        )
        guard let download = unrestricted.value?.download?.nilWhenEmpty,
              let url = URL(string: download) else { return .unavailable }

        succeeded = true
        return .resolved(url: url, filename: unrestricted.value?.filename?.nilWhenEmpty ?? file.name)
    }

    private static func request(_ path: String, key: String, method: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(base)/\(path)")!)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private static func get(_ path: String, key: String) -> URLRequest {
        request(path, key: key, method: "GET")
    }

    private static func delete(_ path: String, key: String) -> URLRequest {
        request(path, key: key, method: "DELETE")
    }

    private static func post(_ path: String, key: String, fields: [String: String]) -> URLRequest {
        var request = self.request(path, key: key, method: "POST")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = DebridResolver.form(fields)
        return request
    }

    private struct AddTorrent: Decodable {
        var id: String?
    }

    private struct TorrentInfo: Decodable {
        var status: String?
        var files: [File]?
        var links: [String]?

        struct File: Decodable {
            var id: Int?
            var path: String?
            var bytes: Int64?

            /// The path is relative to the torrent root, so the name is its
            /// last component.
            var displayName: String {
                let path = path ?? ""
                return path.split(separator: "/").last.map(String.init) ?? path
            }
        }
    }

    private struct Unrestricted: Decodable {
        var filename: String?
        var filesize: Int64?
        var download: String?
    }
}

// MARK: - Torbox

/// `https://api.torbox.app/`, keyed by a bearer token that is also passed as a
/// query parameter on the download request — the API wants it both ways.
///
/// `add_only_if_cached` is what keeps this honest: rather than starting a
/// download the viewer would wait out, a torrent the account doesn't already
/// hold is refused outright with a 409, and the player moves on to another
/// source.
enum TorboxResolver {
    private static let base = "https://api.torbox.app"

    static func resolve(
        _ resolve: StreamClientResolve,
        magnet: String,
        key: String,
        season: Int?,
        episode: Int?
    ) async -> DebridResolveResult {
        let created = await DebridResolver.send(
            createTorrent(magnet: magnet, key: key),
            as: Envelope<CreateData>.self
        )
        if created.status == 409 { return .notCached }
        if created.status == 401 || created.status == 403 { return .failed }
        guard (200..<300).contains(created.status),
              created.value?.success != false,
              let torrentID = created.value?.data?.resolvedID else {
            return .unavailable
        }

        let torrent = await DebridResolver.send(
            get("v1/api/torrents/mylist", key: key, query: [
                URLQueryItem(name: "id", value: String(torrentID)),
                URLQueryItem(name: "bypass_cache", value: "true")
            ]),
            as: Envelope<TorrentData>.self
        )
        let files = torrent.value?.data?.files ?? []
        guard !files.isEmpty else { return .unavailable }

        guard let file = DebridFileSelection.select(
            from: files.map {
                DebridFile(
                    id: $0.id,
                    name: $0.displayName,
                    bytes: $0.size ?? 0,
                    isVideo: $0.mimeType?.lowercased().hasPrefix("video/")
                )
            },
            resolve: resolve,
            season: season,
            episode: episode
        ), let fileID = file.id else { return .unavailable }

        let link = await DebridResolver.send(
            get("v1/api/torrents/requestdl", key: key, query: [
                URLQueryItem(name: "token", value: key),
                URLQueryItem(name: "torrent_id", value: String(torrentID)),
                URLQueryItem(name: "file_id", value: String(fileID)),
                URLQueryItem(name: "zip_link", value: "false"),
                URLQueryItem(name: "redirect", value: "false"),
                URLQueryItem(name: "append_name", value: "false")
            ]),
            as: Envelope<String>.self
        )
        guard let address = link.value?.data?.nilWhenEmpty, let url = URL(string: address) else {
            return .unavailable
        }
        return .resolved(url: url, filename: file.name)
    }

    /// Whether the viewer's Torbox account already holds this torrent. Nil when
    /// there is no key or the answer didn't come — in which case the caller
    /// does not use Torbox. Asking is read-only: nothing is added.
    static func isCached(infoHash: String) async -> Bool? {
        guard let key = await DebridCredentials.shared.key(for: .torbox) else { return nil }
        let request = get("v1/api/torrents/checkcached", key: key, query: [
            URLQueryItem(name: "hash", value: infoHash.lowercased()),
            URLQueryItem(name: "format", value: "object"),
            URLQueryItem(name: "list_files", value: "false")
        ])
        guard let (data, response) = try? await DebridResolver.session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let hits = json["data"] as? [String: Any] { return !hits.isEmpty }
        return false
    }

    /// Which of these torrents the account's Torbox already holds, asked in
    /// bulk (read-only). Nil when there is no key or Torbox didn't answer.
    static func cachedHashes(_ hashes: [String]) async -> Set<String>? {
        guard let key = await DebridCredentials.shared.key(for: .torbox) else {
            print("[torbox] cache check skipped: no Torbox key available")
            return nil
        }
        var found = Set<String>()
        var answered = false
        let unique = Array(Set(hashes.map { $0.lowercased() }))
        for start in stride(from: 0, to: unique.count, by: 40) {
            let batch = unique[start..<min(start + 40, unique.count)]
            let request = get("v1/api/torrents/checkcached", key: key, query: [
                URLQueryItem(name: "hash", value: batch.joined(separator: ",")),
                URLQueryItem(name: "format", value: "object"),
                URLQueryItem(name: "list_files", value: "false")
            ])
            do {
                let (data, response) = try await DebridResolver.session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                guard status == 200, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    print("[torbox] cache check batch failed: HTTP \(status) \(String(decoding: data.prefix(160), as: UTF8.self))")
                    continue
                }
                answered = true
                if let hits = json["data"] as? [String: Any] { found.formUnion(hits.keys.map { $0.lowercased() }) }
            } catch {
                print("[torbox] cache check batch error: \(error.localizedDescription)")
            }
        }
        return answered ? found : nil
    }

    // MARK: Search (fallback when addons found no torrent)

    /// Torbox's own index, used only when the addons came back with nothing
    /// to play. Built to be a light user of the service:
    ///
    /// * one request per title, with cached-ness answered in that same
    ///   request (no follow-up `checkcached`);
    /// * answers kept for 15 minutes, and a repeat of an unanswered lookup is
    ///   not sent again for 2 minutes;
    /// * calls spaced at least 3 seconds apart;
    /// * any 429/403/5xx pauses searching for 10 minutes — no retry loop;
    /// * read-only: only torrents Torbox already holds are returned, and
    ///   nothing is ever added to the account from here.
    private actor SearchGuard {
        static let shared = SearchGuard()
        private var answers: [String: (at: Date, streams: [Stream])] = [:]
        private var coolingUntil = Date.distantPast
        private var lastCall = Date.distantPast
        private var inFlight: [String: Task<[Stream], Never>] = [:]

        func run(_ id: String, _ work: @escaping @Sendable () async -> (streams: [Stream], backOff: Bool)) async -> [Stream] {
            if let hit = answers[id], Date().timeIntervalSince(hit.at) < (hit.streams.isEmpty ? 120 : 900) { return hit.streams }
            if Date() < coolingUntil { return [] }
            if let running = inFlight[id] { return await running.value }
            let wait = 3 - Date().timeIntervalSince(lastCall)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            lastCall = Date()
            let task = Task<[Stream], Never> {
                let (streams, backOff) = await work()
                if backOff { self.cool() } else { self.remember(id, streams) }
                return streams
            }
            inFlight[id] = task
            let streams = await task.value
            inFlight[id] = nil
            return streams
        }
        private func cool() { coolingUntil = Date().addingTimeInterval(600) }
        private func remember(_ id: String, _ streams: [Stream]) { answers[id] = (Date(), streams) }
    }

    /// Cached torrents for an IMDb title (`tt…`, or `tt…:season:episode`).
    static func search(type: String, id: String) async -> [Stream] {
        guard id.hasPrefix("tt"), let key = await DebridCredentials.shared.key(for: .torbox) else { return [] }
        return await SearchGuard.shared.run(id) {
            let parts = id.split(separator: ":").map(String.init)
            var query = [
                URLQueryItem(name: "metadata", value: "false"),
                URLQueryItem(name: "check_cache", value: "true"),
                URLQueryItem(name: "check_owned", value: "false"),
                URLQueryItem(name: "search_user_engines", value: "false")
            ]
            if type == "series", parts.count >= 3 {
                query.append(URLQueryItem(name: "season", value: parts[1]))
                query.append(URLQueryItem(name: "episode", value: parts[2]))
            }
            var components = URLComponents(string: "https://search-api.torbox.app/torrents/imdb:\(parts[0])")!
            components.queryItems = query
            var request = URLRequest(url: components.url!)
            request.timeoutInterval = 12
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, response) = try? await DebridResolver.session.data(for: request),
                  let status = (response as? HTTPURLResponse)?.statusCode else { return ([], false) }
            if status == 429 || status == 403 || status >= 500 { return ([], true) }
            guard status == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = (json["data"] as? [String: Any])?["torrents"] as? [[String: Any]] else { return ([], false) }
            var streams: [Stream] = []
            for item in list where (item["cached"] as? Bool) == true {
                guard let hash = (item["hash"] as? String)?.lowercased(), !hash.isEmpty else { continue }
                let name = (item["raw_title"] as? String) ?? (item["title"] as? String) ?? hash
                let size = (item["size"] as? Int64) ?? Int64((item["size"] as? Int) ?? 0)
                let sizeText = size > 0 ? "\n💾 " + ByteCountFormatter.string(fromByteCount: size, countStyle: .file) : ""
                let blob: [String: Any] = ["name": "Torbox", "title": name + sizeText, "infoHash": hash]
                guard let raw = try? JSONSerialization.data(withJSONObject: blob),
                      var stream = try? JSONDecoder().decode(Stream.self, from: raw) else { continue }
                var resolve = StreamClientResolve()
                resolve.type = "debrid"
                resolve.service = "torbox"
                resolve.infoHash = hash
                resolve.isCached = true
                stream.clientResolve = resolve
                stream.addonName = "Torbox"
                streams.append(stream)
                if streams.count >= 15 { break }
            }
            return (streams, false)
        }
    }

    enum QueueResult { case queued, missingKey, failed }

    /// Adds an uncached torrent to the viewer's own Torbox account so the
    /// service fetches it. Only ever called after the viewer confirms: the
    /// request shows up in their Torbox transfer history, and under Torbox's
    /// terms they are responsible for what they add.
    static func queue(_ resolve: StreamClientResolve) async -> QueueResult {
        guard let magnet = resolve.magnet else { return .failed }
        guard let key = await DebridCredentials.shared.key(for: .torbox) else { return .missingKey }
        let created = await DebridResolver.send(
            createTorrent(magnet: magnet, key: key, onlyIfCached: false),
            as: Envelope<CreateData>.self
        )
        guard (200..<300).contains(created.status), created.value?.success != false else { return .failed }
        return .queued
    }

    /// Like `queue`, but says in words what Torbox answered, for the loading screen.
    static func queueReporting(_ resolve: StreamClientResolve) async -> (QueueResult, String) {
        guard let magnet = resolve.magnet else { return (.failed, "no magnet to send") }
        guard let key = await DebridCredentials.shared.key(for: .torbox) else {
            return (.missingKey, "no Torbox key on this account")
        }
        let created = await DebridResolver.send(
            createTorrent(magnet: magnet, key: key, onlyIfCached: false),
            as: Envelope<CreateData>.self
        )
        if (200..<300).contains(created.status), created.value?.success != false { return (.queued, "added") }
        let why = created.value?.error ?? "HTTP \(created.status)"
        return (.failed, "Torbox refused it (\(why))")
    }

    /// Where the account's copy of a torrent stands, e.g. "downloading 34%".
    static func progress(infoHash: String) async -> String? {
        guard let key = await DebridCredentials.shared.key(for: .torbox) else { return nil }
        let request = get("v1/api/torrents/mylist", key: key, query: [URLQueryItem(name: "bypass_cache", value: "true")])
        guard let (data, _) = try? await DebridResolver.session.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["data"] as? [[String: Any]],
              let item = list.first(where: { ($0["hash"] as? String)?.lowercased() == infoHash.lowercased() }) else { return nil }
        let state = (item["download_state"] as? String) ?? "queued"
        let fraction = (item["progress"] as? Double) ?? 0
        return fraction > 0 && fraction < 1 ? "\(state) \(Int(fraction * 100))%" : state
    }

    private static func get(_ path: String, key: String, query: [URLQueryItem]) -> URLRequest {
        var components = URLComponents(string: "\(base)/\(path)")!
        components.queryItems = query
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    /// The create endpoint takes multipart form data, which is three fields and
    /// a boundary rather than a dependency.
    private static func createTorrent(magnet: String, key: String, onlyIfCached: Bool = true) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(base)/v1/api/torrents/createtorrent")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let boundary = "nuvio.\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = ""
        for (field, value) in [
            ("magnet", magnet),
            ("add_only_if_cached", onlyIfCached ? "true" : "false"),
            ("allow_zip", "false")
        ] {
            body += "--\(boundary)\r\n"
            body += "Content-Disposition: form-data; name=\"\(field)\"\r\n\r\n"
            body += "\(value)\r\n"
        }
        body += "--\(boundary)--\r\n"
        request.httpBody = body.data(using: .utf8)
        return request
    }

    /// Every Torbox response is wrapped like this.
    private struct Envelope<T: Decodable>: Decodable {
        var success: Bool?
        var data: T?
        var error: String?
    }

    private struct CreateData: Decodable {
        var torrentID: Int?
        var id: Int?

        enum CodingKeys: String, CodingKey {
            case torrentID = "torrent_id"
            case id
        }

        var resolvedID: Int? { torrentID ?? id }
    }

    private struct TorrentData: Decodable {
        var id: Int?
        var name: String?
        var files: [File]?

        struct File: Decodable {
            var id: Int?
            var name: String?
            var shortName: String?
            var mimeType: String?
            var size: Int64?

            enum CodingKeys: String, CodingKey {
                case id, name, size
                case shortName = "short_name"
                case mimeType = "mimetype"
            }

            var displayName: String {
                shortName?.nilWhenEmpty
                    ?? name?.split(separator: "/").last.map(String.init)
                    ?? ""
            }
        }
    }
}
