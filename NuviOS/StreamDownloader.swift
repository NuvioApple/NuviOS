import Foundation
import Combine

#if os(macOS)

/// Saves a stream's file to disk, from the address a debrid service (or any
/// addon) minted. Only ever started by a deliberate tap on Download.
///
/// Files land in `Downloads/NuviOS`. One download runs per URL at a time, and
/// progress is published so the picker can show it and offer Cancel.
@MainActor
final class StreamDownloader: NSObject, ObservableObject {
    static let shared = StreamDownloader()

    struct Item: Identifiable, Equatable {
        enum State: Equatable {
            case running(Double?)       // fraction, nil while the size is unknown
            case finished(URL)
            case failed(String)
        }
        let id = UUID()
        let name: String
        var state: State
    }

    @Published private(set) var items: [Item] = []

    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    private var tasks: [Int: UUID] = [:]            // task id -> item id
    private var names: [UUID: String] = [:]
    private var running: [UUID: URLSessionDownloadTask] = [:]

    /// Starts saving `url` under `filename`.
    func start(url: URL, headers: [String: String], filename: String) {
        let item = Item(name: Self.safeName(filename), state: .running(nil))
        items.insert(item, at: 0)

        var request = URLRequest(url: url)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let task = session.downloadTask(with: request)
        tasks[task.taskIdentifier] = item.id
        names[item.id] = item.name
        running[item.id] = task
        task.resume()
    }

    func cancel(_ item: Item) {
        running[item.id]?.cancel()
        running[item.id] = nil
        items.removeAll { $0.id == item.id }
    }

    func clearFinished() {
        items.removeAll { if case .running = $0.state { false } else { true } }
    }

    // MARK: Plumbing

    private func update(_ id: UUID, _ state: Item.State) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = state
    }

    nonisolated static func safeName(_ raw: String) -> String {
        let last = raw.split(separator: "/").last.map(String.init) ?? raw
        let cleaned = last.components(separatedBy: CharacterSet(charactersIn: ":\\?*\"<>|")).joined(separator: "_")
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "NuviOS download" : trimmed
    }

    /// `Downloads/NuviOS/<name>`, with " 2", " 3"… when the name is taken.
    nonisolated static func destination(for name: String) throws -> URL {
        let fm = FileManager.default
        let downloads = try fm.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let folder = downloads.appendingPathComponent("NuviOS", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name)
        var n = 2
        while fm.fileExists(atPath: candidate.path) {
            let numbered = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            candidate = folder.appendingPathComponent(numbered)
            n += 1
        }
        return candidate
    }
}

extension StreamDownloader: URLSessionDownloadDelegate {
    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let fraction = totalBytesExpectedToWrite > 0
            ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : nil
        let task = downloadTask.taskIdentifier
        Task { @MainActor in
            guard let id = tasks[task] else { return }
            update(id, .running(fraction))
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // The temp file is deleted when this returns, so it is moved here.
        let task = downloadTask.taskIdentifier
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        let moved: Result<URL, Error> = Result {
            guard (200..<300).contains(status) else {
                throw NSError(domain: "NuviOS", code: status,
                              userInfo: [NSLocalizedDescriptionKey: "The source answered HTTP \(status)"])
            }
            let name = DispatchQueue.main.sync { MainActor.assumeIsolated {
                self.tasks[task].flatMap { self.names[$0] } ?? "NuviOS download"
            } }
            let target = try Self.destination(for: name)
            try FileManager.default.moveItem(at: location, to: target)
            return target
        }
        Task { @MainActor in
            guard let id = tasks[task] else { return }
            running[id] = nil
            switch moved {
            case .success(let url): update(id, .finished(url))
            case .failure(let error): update(id, .failed(error.localizedDescription))
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, (error as NSError).code != NSURLErrorCancelled else { return }
        let identifier = task.taskIdentifier
        Task { @MainActor in
            guard let id = tasks[identifier] else { return }
            running[id] = nil
            update(id, .failed(error.localizedDescription))
        }
    }
}

#endif
