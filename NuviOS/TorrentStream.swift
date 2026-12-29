import Foundation
import Network

// Playing a torrent without a debrid service.
//
// libtorrent (wrapped by `NVTorrent`) downloads the chosen file front to back.
// `TorrentStreamServer` then serves that file from `http://127.0.0.1:<port>`,
// answering range requests by waiting for the pieces they need — so the
// player, which only ever sees an ordinary link, opens it, seeks in it and
// resumes it exactly as it would any other source.

/// A torrent being streamed, and the local address that plays it.
nonisolated final class TorrentPlayback: @unchecked Sendable {
    static let shared = TorrentPlayback()

    private let lock = NSLock()
    private var active: (torrent: NVTorrent, server: TorrentStreamServer)?

    /// Downloads left behind when the app was quit mid-film are removed.
    private init() {
        let temporary = FileManager.default.temporaryDirectory
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? [])
            .filter { $0.hasPrefix("NuviOS-torrent-") }
        guard !left.isEmpty else { return }
        Self.closing.async {
            for name in left { try? FileManager.default.removeItem(at: temporary.appendingPathComponent(name)) }
        }
    }

    /// Closing a session tells every tracker goodbye and deletes the download,
    /// which can take seconds, so it never happens on the caller's thread.
    private static let closing = DispatchQueue(label: "nuvios.torrent.closing", qos: .utility)

    private static func close(_ torrent: NVTorrent) {
        closing.async { torrent.stop() }
    }

    /// Whatever is playing is stopped when the next thing starts.
    func stop() {
        lock.lock()
        let current = active
        active = nil
        playerBuffer = nil
        lock.unlock()
        current?.server.stop()
        if let current { Self.close(current.torrent) }
    }

    /// Nil until the player has reported on this stream; a bar drawn before
    /// then would claim progress nobody has measured.
    private var playerBuffer: Float?

    /// What the player itself reports as its buffer (0–100), so the badge
    /// shows the number that actually decides when the picture starts.
    func setPlayerBuffer(_ percent: Float) {
        lock.lock()
        playerBuffer = percent
        lock.unlock()
    }

    /// What the player has buffered, 0…1. Nil when no torrent is playing or
    /// nothing has been reported. Never asks the torrent itself: that waits on
    /// its network thread, and this is read while drawing.
    var buffered: Double? {
        lock.lock(); defer { lock.unlock() }
        guard active != nil else { return nil }
        return playerBuffer.map { Double($0) / 100 }
    }

    private func adopt(_ torrent: NVTorrent, _ server: TorrentStreamServer) {
        lock.lock()
        let previous = active
        active = (torrent, server)
        playerBuffer = nil
        lock.unlock()
        previous?.server.stop()
        if let previous { Self.close(previous.torrent) }
    }

    enum TorrentError: LocalizedError {
        case badMagnet
        case noMetadata
        case noVideo
        case noData(String)
        case server

        var errorDescription: String? {
            switch self {
            case .badMagnet: "That torrent link isn't valid."
            case .noMetadata: "Couldn't find any peers for this torrent. It may be dead."
            case .noVideo: "There's no video file in this torrent."
            case .noData(let detail): detail
            case .server: "Couldn't start the local player address."
            }
        }
    }

    /// Public trackers added to every magnet, since an addon that hands over a
    /// bare info hash gives the swarm nothing to be found by but the DHT.
    static let defaultTrackers = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.demonii.com:1337/announce",
        "udp://open.tracker.cl:1337/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://open.stealth.si:80/announce",
        "udp://exodus.desync.com:6969/announce",
        "udp://tracker.tiny-vps.com:6969/announce",
        "udp://tracker.moeking.me:6969/announce",
        "udp://explodie.org:6969/announce",
        "udp://opentracker.i2p.rocks:6969/announce",
        "udp://tracker.dler.org:6969/announce",
        "udp://tracker-udp.gbitt.info:80/announce",
        "udp://tracker.bittor.pw:1337/announce",
        "udp://p4p.arenabg.com:1337/announce",
        "udp://tracker.openbittorrent.com:6969/announce",
        "udp://open.dstud.io:6969/announce",
        "udp://tracker.theoks.net:6969/announce",
        "udp://retracker.lanta-net.ru:2710/announce",
        "udp://tracker1.bt.moack.co.kr:80/announce",
        "udp://ipv4.tracker.harry.lu:80/announce",
    ]

    /// The magnet for a stream result.
    static func magnet(for stream: Stream) -> String? {
        if let url = stream.url?.trimmed, url.lowercased().hasPrefix("magnet:") { return url }
        guard let hash = stream.infoHash?.trimmed, !hash.isEmpty else { return nil }
        var magnet = "magnet:?xt=urn:btih:\(hash)"
        var trackers = Set<String>()
        for source in stream.sources ?? [] {
            let value = source.hasPrefix("tracker:") ? String(source.dropFirst(8)) : source
            if value.contains("://") { trackers.insert(value) }
        }
        for tracker in trackers.sorted() + defaultTrackers {
            let escaped = tracker.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? tracker
            magnet += "&tr=\(escaped)"
        }
        return magnet
    }

    /// Connects to the swarm, picks the file, buffers its start, and returns
    /// the address that plays it. `status` is told what is happening, for the
    /// loading screen.
    ///
    /// `@concurrent` because reading blocks its thread until the bytes arrive.
    /// Without it this runs on the caller's thread, which is the main one, and
    /// the whole app stops answering until the torrent does.
    @concurrent
    func open(
        magnet: String,
        fileIndex: Int?,
        season: Int?,
        episode: Int?,
        status: @escaping @Sendable (String) -> Void
    ) async throws -> (url: URL, filename: String) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NuviOS-torrent-\(UUID().uuidString)", isDirectory: true)
        let torrent = NVTorrent(directory: directory)
        guard torrent.addMagnet(magnet) else {
            Self.close(torrent)
            throw TorrentError.badMagnet
        }

        do {
            // 1. The file list: arrives from peers, so it needs some.
            status("Finding peers…")
            let metadataDeadline = Date().addingTimeInterval(25)
            while !torrent.hasMetadata {
                try Task.checkCancellation()
                if Date() > metadataDeadline { throw TorrentError.noMetadata }
                status("Finding peers… \(torrent.peers) connected")
                try await Task.sleep(nanoseconds: 500_000_000)
            }

            // 2. Which file.
            let files = torrent.files
            let candidates = files.enumerated().map { index, file in
                DebridFile(
                    id: index,
                    name: (file["path"] as? String) ?? "",
                    bytes: (file["size"] as? NSNumber)?.int64Value ?? 0,
                    isVideo: nil
                )
            }
            var resolve = StreamClientResolve()
            resolve.fileIdx = fileIndex
            guard let chosen = DebridFileSelection.select(
                from: candidates, resolve: resolve, season: season, episode: episode
            ), let index = chosen.id else { throw TorrentError.noVideo }
            torrent.selectFile(index)

            // 3. Serve it, then wait for the first bytes so the player isn't
            // opened onto a stall.
            let server = TorrentStreamServer(torrent: torrent, fileSize: chosen.bytes, filename: chosen.name)
            guard let url = try await server.start() else { throw TorrentError.server }

            let bufferDeadline = Date().addingTimeInterval(30)
            while true {
                try Task.checkCancellation()
                if torrent.readOffset(0, length: 16_384, timeout: 0.5) != nil { break }
                if let message = torrent.errorMessage { throw TorrentError.noData(message) }
                if Date() > bufferDeadline {
                    throw TorrentError.noData("Peers were found but sent nothing. Try another source.")
                }
                let speed = ByteCountFormatter.string(fromByteCount: Int64(torrent.downloadRate), countStyle: .file)
                // Of the first stretch the player needs, not of the whole file.
                let needed = Double(min(chosen.bytes, 16_000_000))
                let percent = needed > 0 ? min(99, Int(torrent.progress * Double(chosen.bytes) / needed * 100)) : 0
                status("Buffering \(percent)% · \(torrent.peers) peers · \(speed)/s")
            }

            adopt(torrent, server)
            return (url, (chosen.name as NSString).lastPathComponent)
        } catch {
            Self.close(torrent)
            throw error
        }
    }
}

// MARK: - The local server

/// A minimal HTTP/1.1 file server for one torrent file, bound to loopback.
nonisolated final class TorrentStreamServer: @unchecked Sendable {
    private let torrent: NVTorrent
    private let fileSize: Int64
    private let contentType: String
    private let queue = DispatchQueue(label: "nuvios.torrent.server")
    private var listener: NWListener?
    private let cancelledLock = NSLock()
    private var stopped = false

    init(torrent: NVTorrent, fileSize: Int64, filename: String) {
        self.torrent = torrent
        self.fileSize = fileSize
        self.contentType = Self.contentType(for: filename)
    }

    func start() async throws -> URL? {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        self.listener = listener

        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        return try await withCheckedThrowingContinuation { continuation in
            let resumed = ResumeOnce()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.take(), let port = listener.port {
                        continuation.resume(returning: URL(string: "http://127.0.0.1:\(port.rawValue)/stream"))
                    }
                case .failed(let error):
                    if resumed.take() { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        cancelledLock.lock(); stopped = true; cancelledLock.unlock()
        listener?.cancel()
        listener = nil
    }

    private var isStopped: Bool {
        cancelledLock.lock(); defer { cancelledLock.unlock() }
        return stopped
    }

    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func take() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(connection, buffer: Data())
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                DispatchQueue.global(qos: .userInitiated).async { self.respond(to: head, on: connection) }
            } else if error != nil || isComplete || buffer.count > 65_536 {
                connection.cancel()
            } else {
                self.receiveRequest(connection, buffer: buffer)
            }
        }
    }

    private func respond(to head: String, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { return connection.cancel() }
        let method = String(parts[0]).uppercased()
        guard method == "GET" || method == "HEAD" else {
            return sendHead(connection, status: "405 Method Not Allowed", headers: ["Content-Length": "0"], finish: true)
        }

        var start: Int64 = 0
        var end: Int64 = fileSize - 1
        var partial = false
        if let rangeLine = lines.first(where: { $0.lowercased().hasPrefix("range:") }),
           let spec = rangeLine.split(separator: "=", maxSplits: 1).last {
            let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            if bounds.count == 2 {
                if let first = Int64(bounds[0].trimmingCharacters(in: .whitespaces)) {
                    start = first
                    if let last = Int64(bounds[1].trimmingCharacters(in: .whitespaces)) { end = min(last, fileSize - 1) }
                } else if let suffix = Int64(bounds[1].trimmingCharacters(in: .whitespaces)) {
                    start = max(0, fileSize - suffix)
                }
                partial = true
            }
        }
        guard start >= 0, start < fileSize, end >= start else {
            return sendHead(
                connection,
                status: "416 Range Not Satisfiable",
                headers: ["Content-Range": "bytes */\(fileSize)", "Content-Length": "0"],
                finish: true
            )
        }

        let length = end - start + 1
        var headers = [
            "Content-Type": contentType,
            "Accept-Ranges": "bytes",
            "Content-Length": String(length),
            "Connection": "close",
        ]
        if partial { headers["Content-Range"] = "bytes \(start)-\(end)/\(fileSize)" }
        sendHead(connection, status: partial ? "206 Partial Content" : "200 OK", headers: headers, finish: method == "HEAD")
        guard method == "GET" else { return }

        // The body: waits on the torrent for each slice, one send at a time so
        // a slow player holds the download back rather than filling memory.
        //
        // A jump closes this connection and opens another. The body would only
        // find that out by sending, which it can't while it waits for bytes
        // nobody wants any more, so the close is listened for instead.
        let reader = torrent.beginReader(at: start)
        defer { torrent.endReader(reader) }
        watchForClose(connection) { [torrent] in torrent.endReader(reader) }

        var offset = start
        let chunk = 256 * 1024
        while offset <= end, !isStopped {
            let want = Int(min(Int64(chunk), end - offset + 1))
            guard let data = torrent.readOffset(offset, length: want, timeout: 120, reader: reader), !data.isEmpty else { break }
            let sent = DispatchSemaphore(value: 0)
            var failed = false
            connection.send(content: data, completion: .contentProcessed { error in
                failed = error != nil
                sent.signal()
            })
            sent.wait()
            if failed { break }
            offset += Int64(data.count)
        }
        connection.cancel()
    }

    /// Calls `closed` once, when the player hangs up.
    private func watchForClose(_ connection: NWConnection, closed: @escaping @Sendable () -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] _, _, isComplete, error in
            guard let self, !isComplete, error == nil else { return closed() }
            self.watchForClose(connection, closed: closed)
        }
    }

    private func sendHead(_ connection: NWConnection, status: String, headers: [String: String], finish: Bool) {
        var text = "HTTP/1.1 \(status)\r\n"
        for (key, value) in headers { text += "\(key): \(value)\r\n" }
        text += "\r\n"
        let sent = DispatchSemaphore(value: 0)
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in sent.signal() })
        sent.wait()
        if finish { connection.cancel() }
    }

    private static func contentType(for filename: String) -> String {
        switch (filename as NSString).pathExtension.lowercased() {
        case "mp4", "m4v": "video/mp4"
        case "mkv": "video/x-matroska"
        case "webm": "video/webm"
        case "mov": "video/quicktime"
        case "avi": "video/x-msvideo"
        case "ts", "m2ts": "video/mp2t"
        default: "application/octet-stream"
        }
    }
}
