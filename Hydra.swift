import SwiftUI

// MARK: - App & UI

@main
struct HydraApp: App {
    @StateObject private var manager = DownloadManager()
    var body: some Scene {
        WindowGroup { ContentView().environmentObject(manager) }
    }
}

struct ContentView: View {
    @EnvironmentObject var manager: DownloadManager
    @State private var showAdd = false
    @State private var link = ""

    var body: some View {
        NavigationStack {
            List {
                ForEach(manager.items) { item in
                    DownloadRow(item: item)
                }
                .onDelete { offsets in
                    offsets.map { manager.items[$0] }.forEach { manager.remove($0) }
                }
            }
            .overlay {
                if manager.items.isEmpty {
                    ContentUnavailableView("No downloads", systemImage: "arrow.down.circle",
                                           description: Text("Tap + and paste a link."))
                }
            }
            .navigationTitle("Hydra")
            .toolbar {
                Button { showAdd = true } label: { Image(systemName: "plus") }
            }
            .alert("New download", isPresented: $showAdd) {
                TextField("https://…", text: $link)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                Button("Download") { manager.add(link); link = "" }
                Button("Cancel", role: .cancel) { link = "" }
            }
        }
    }
}

struct DownloadRow: View {
    @ObservedObject var item: DownloadItem
    @EnvironmentObject var manager: DownloadManager

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(item.fileName).lineLimit(1)
                if item.state != .completed { ProgressView(value: item.progress) }
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            action.font(.title2).buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var subtitle: String {
        let of = item.totalBytes > 0 ? " of \(size(item.totalBytes))" : ""
        switch item.state {
        case .queued: return "Waiting…"
        case .paused: return "Paused · \(size(item.receivedBytes))\(of)"
        case .failed: return item.error ?? "Failed"
        case .completed: return size(item.totalBytes)
        case .downloading:
            var text = "\(size(item.receivedBytes))\(of) · \(size(Int64(item.speed)))/s"
            if item.totalBytes > 0, item.speed > 1 {
                let s = Int(Double(item.totalBytes - item.receivedBytes) / item.speed)
                text += String(format: " · %d:%02d left", s / 60, s % 60)
            }
            return text
        }
    }

    @ViewBuilder private var action: some View {
        switch item.state {
        case .downloading, .queued:
            Button { manager.pause(item) } label: { Image(systemName: "pause.circle.fill") }
        case .paused:
            Button { manager.resume(item) } label: { Image(systemName: "play.circle.fill") }
        case .failed:
            Button { manager.resume(item) } label: { Image(systemName: "arrow.clockwise.circle.fill") }
        case .completed:
            if let url = item.destURL {
                ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
            }
        }
    }
}

// MARK: - Download manager

enum DownloadState { case queued, downloading, paused, completed, failed }

enum DownloadError: LocalizedError {
    case badStatus(Int)
    var errorDescription: String? {
        switch self {
        case .badStatus(let code): return "Server replied with status \(code)"
        }
    }
}

struct Segment {
    let start: Int64
    let end: Int64              // inclusive
    var written: Int64 = 0
    var length: Int64 { end - start + 1 }
    var isDone: Bool { written >= length }
}

@MainActor
final class DownloadItem: ObservableObject, Identifiable {
    let url: URL
    @Published var fileName: String
    @Published var state = DownloadState.queued
    @Published var totalBytes: Int64 = 0
    @Published var receivedBytes: Int64 = 0
    @Published var speed: Double = 0          // bytes per second
    @Published var error: String?

    var segments: [Segment] = []
    var supportsRanges = false
    var destURL: URL?
    var partURL: URL? { destURL?.appendingPathExtension("part") }
    var task: Task<Void, Never>?

    var progress: Double? { totalBytes > 0 ? Double(receivedBytes) / Double(totalBytes) : nil }

    init(url: URL) {
        self.url = url
        fileName = url.lastPathComponent.isEmpty ? "download" : url.lastPathComponent
    }
}

@MainActor
final class DownloadManager: ObservableObject {
    @Published private(set) var items: [DownloadItem] = []
    private let maxConcurrent = 3

    // MARK: Actions

    func add(_ text: String) {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased()) else { return }
        items.insert(DownloadItem(url: url), at: 0)
        pump()
    }

    func pause(_ item: DownloadItem) {
        guard item.state == .downloading || item.state == .queued else { return }
        item.task?.cancel()
        item.state = .paused
        item.speed = 0
        pump()
    }

    func resume(_ item: DownloadItem) {
        guard item.state == .paused || item.state == .failed else { return }
        item.state = .queued
        item.error = nil
        pump()
    }

    func remove(_ item: DownloadItem) {
        item.task?.cancel()
        if item.state != .completed, let part = item.partURL {
            try? FileManager.default.removeItem(at: part)
        }
        items.removeAll { $0 === item }
        pump()
    }

    // MARK: Queue

    private func pump() {
        var free = maxConcurrent - items.filter { $0.state == .downloading }.count
        for item in items.reversed() where item.state == .queued && free > 0 {
            begin(item)
            free -= 1
        }
    }

    private func begin(_ item: DownloadItem) {
        item.state = .downloading
        let previous = item.task           // wait for a paused run to finish saving its progress
        item.task = Task { [self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await run(item)
        }
    }

    // MARK: One download

    private func run(_ item: DownloadItem) async {
        let loader = SegmentLoader()
        let ticker = Task { [self] in await tick(item, loader) }
        defer { commit(item, loader); loader.close(); ticker.cancel() }

        do {
            if item.segments.isEmpty { await probe(item) }
            try prepareFile(item)

            let ranged = item.supportsRanges
            let work: [(Int, URLRequest, Int64)] = item.segments.indices.compactMap { i in
                let s = item.segments[i]
                guard !s.isDone else { return nil }
                var r = URLRequest(url: item.url)
                r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                if ranged { r.setValue("bytes=\(s.start + s.written)-\(s.end)", forHTTPHeaderField: "Range") }
                return (i, r, ranged ? s.start + s.written : 0)
            }
            let part = item.partURL!
            let status = ranged ? 206 : 200

            try await withThrowingTaskGroup(of: Void.self) { group in
                for (i, request, offset) in work {
                    group.addTask {
                        try await loader.load(request, segment: i, file: part, offset: offset, status: status)
                    }
                }
                try await group.waitForAll()
            }

            commit(item, loader)
            if item.totalBytes == 0 { item.totalBytes = item.receivedBytes }
            try FileManager.default.moveItem(at: part, to: item.destURL!)
            item.state = .completed
            item.speed = 0
        } catch {
            guard !Task.isCancelled else { return }     // paused or removed
            item.state = .failed
            item.error = error.localizedDescription
            item.speed = 0
        }
        pump()
    }

    /// Asks the server for size, range support and file name, then splits the file.
    private func probe(_ item: DownloadItem) async {
        var head = URLRequest(url: item.url)
        head.httpMethod = "HEAD"
        head.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let http = (try? await URLSession.shared.data(for: head))?.1 as? HTTPURLResponse

        var length: Int64 = 0
        if let http, (200..<300).contains(http.statusCode) {
            length = max(http.expectedContentLength, 0)
            let acceptRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased()
            item.supportsRanges = length > 0 && acceptRanges.contains("bytes")
            if let name = http.suggestedFilename { item.fileName = name }
        }
        item.totalBytes = length

        if item.supportsRanges {
            let n = length < 2_000_000 ? 1 : (length < 50_000_000 ? 4 : 8)
            let size = length / Int64(n)
            item.segments = (0..<n).map { i in
                let start = Int64(i) * size
                return Segment(start: start, end: i == n - 1 ? length - 1 : start + size - 1)
            }
        } else {
            item.segments = [Segment(start: 0, end: length > 0 ? length - 1 : Int64.max - 1)]
        }
        item.destURL = uniqueDestination(for: item.fileName)
    }

    /// Creates the .part file (pre-sized when ranges work). Restarts if it vanished.
    private func prepareFile(_ item: DownloadItem) throws {
        let fm = FileManager.default
        guard let part = item.partURL else { return }
        if !fm.fileExists(atPath: part.path) || !item.supportsRanges {
            fm.createFile(atPath: part.path, contents: nil)
            for i in item.segments.indices { item.segments[i].written = 0 }
            if item.supportsRanges {
                let h = try FileHandle(forWritingTo: part)
                try h.truncate(atOffset: UInt64(item.totalBytes))
                try h.close()
            }
        }
    }

    private func uniqueDestination(for name: String) -> URL {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var url = docs.appendingPathComponent(name)
        var n = 1
        while fm.fileExists(atPath: url.path) || fm.fileExists(atPath: url.appendingPathExtension("part").path) {
            url = docs.appendingPathComponent("\(base) (\(n))" + (ext.isEmpty ? "" : ".\(ext)"))
            n += 1
        }
        return url
    }

    /// Folds this run's byte counts into the saved segment progress (safe to call twice).
    private func commit(_ item: DownloadItem, _ loader: SegmentLoader) {
        for i in item.segments.indices { item.segments[i].written += loader.takeBytes(forSegment: i) }
        item.receivedBytes = item.segments.reduce(0) { $0 + $1.written }
    }

    /// Updates progress and smoothed speed a few times a second.
    private func tick(_ item: DownloadItem, _ loader: SegmentLoader) async {
        var last = item.receivedBytes
        var lastDate = Date()
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 300_000_000)
            let live = item.segments.indices.reduce(Int64(0)) {
                $0 + item.segments[$1].written + loader.bytes(forSegment: $1)
            }
            let now = Date()
            let rate = Double(live - last) / max(now.timeIntervalSince(lastDate), 0.001)
            item.speed = item.speed == 0 ? rate : item.speed * 0.6 + rate * 0.4
            item.receivedBytes = live
            last = live
            lastDate = now
        }
    }
}

// MARK: - Parallel segment loader

/// Downloads byte ranges in parallel and writes each one straight into
/// its place in a single pre-allocated file (no merge step needed).
final class SegmentLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class Job {
        let handle: FileHandle
        let segment: Int
        let status: Int
        let continuation: CheckedContinuation<Void, Error>
        var failure: Error?
        init(handle: FileHandle, segment: Int, status: Int, continuation: CheckedContinuation<Void, Error>) {
            self.handle = handle; self.segment = segment
            self.status = status; self.continuation = continuation
        }
    }

    private let lock = NSLock()
    private var jobs: [Int: Job] = [:]
    private var counts: [Int: Int64] = [:]
    private var session: URLSession!

    override init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 8
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    /// The session retains its delegate, so call this when finished.
    func close() { session.invalidateAndCancel() }

    func bytes(forSegment i: Int) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return counts[i] ?? 0
    }

    /// Returns this run's byte count for a segment and resets it.
    func takeBytes(forSegment i: Int) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return counts.removeValue(forKey: i) ?? 0
    }

    func load(_ request: URLRequest, segment: Int, file: URL, offset: Int64, status: Int) async throws {
        try Task.checkCancellation()
        let handle = try FileHandle(forWritingTo: file)
        try handle.seek(toOffset: UInt64(offset))
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.lock()
                jobs[task.taskIdentifier] = Job(handle: handle, segment: segment, status: status, continuation: c)
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock(); let job = jobs[dataTask.taskIdentifier]; lock.unlock()
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if let job, code == job.status {
            completionHandler(.allow)
        } else {
            job?.failure = DownloadError.badStatus(code)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); let job = jobs[dataTask.taskIdentifier]; lock.unlock()
        guard let job else { return }
        do {
            try job.handle.write(contentsOf: data)
            lock.lock(); counts[job.segment, default: 0] += Int64(data.count); lock.unlock()
        } catch {
            job.failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let job = jobs.removeValue(forKey: task.taskIdentifier); lock.unlock()
        guard let job else { return }
        try? job.handle.close()
        if let failure = job.failure { job.continuation.resume(throwing: failure) }
        else if let error { job.continuation.resume(throwing: error) }
        else { job.continuation.resume() }
    }
}
