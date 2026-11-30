import Foundation
import Observation

actor ConcurrencyGate {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func acquire() async {
        while running >= limit {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
        running += 1
    }

    func release() {
        running = max(0, running - 1)
        if !waiters.isEmpty {
            waiters.removeFirst().resume()
        }
    }
}

enum MediaIntegrity {
    static func fileSize(at url: URL) -> Int64 {
        let value = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
        return value?.int64Value ?? 0
    }

    /// Smallest byte offset the container claims to need. Nil if not MP4/MOV or unreadable.
    static func declaredEnd(at url: URL) -> Int64? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let fileSize = fileSize(at: url)
        guard fileSize >= 8 else { return nil }

        var offset: Int64 = 0
        var sawMedia = false
        var declared: Int64 = 0
        for _ in 0..<32 {
            guard offset + 8 <= fileSize else { break }
            do {
                try handle.seek(toOffset: UInt64(offset))
                guard let header = try handle.read(upToCount: 8), header.count == 8 else { break }
                let boxSize = header.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                let type = String(bytes: header.suffix(4), encoding: .ascii) ?? ""
                var headerLen: Int64 = 8
                var real = Int64(boxSize)
                if boxSize == 1 {
                    guard let large = try handle.read(upToCount: 8), large.count == 8 else { break }
                    real = large.reduce(Int64(0)) { ($0 << 8) | Int64($1) }
                    headerLen = 16
                } else if boxSize == 0 {
                    real = fileSize - offset
                }
                if real < headerLen { return fileSize + 1 }
                declared = max(declared, offset + real)
                if type == "mdat" || type == "moov" { sawMedia = true }
                if real == 0 { break }
                offset += real
            } catch {
                break
            }
        }
        return sawMedia ? declared : nil
    }

    static func isComplete(at url: URL, expectedSize: Int64) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let size = fileSize(at: url)
        if size <= 0 { return false }
        if expectedSize > 1024, size < expectedSize { return false }
        if let declared = declaredEnd(at: url), size < declared { return false }
        return true
    }

    /// Header is intact enough for a player to open, even if mdat is truncated.
    static func isPlayable(at url: URL) -> Bool {
        let size = fileSize(at: url)
        guard size >= 64 * 1024 else { return false }
        if declaredEnd(at: url) != nil { return true }
        return size >= 1024 * 1024
    }
}

enum TransferFailure: LocalizedError {
    case invalidResponse(String)
    case shortRange(Int64, Int64)
    case shortDeclared(Int64, Int64)
    case boundaryAvailable
    case unsatisfiedRange(Int64?)

    var errorDescription: String? {
        switch self {
        case .invalidResponse(let message): return message
        case .shortRange(let received, let total): return "当前来源未返回全部数据（\(received) / \(total)）"
        case .shortDeclared(let received, let total): return "当前来源声明的文件长度不足（\(received) / \(total)）"
        case .boundaryAvailable: return "边界可用，继续原来源下载"
        case .unsatisfiedRange: return "当前来源拒绝续传"
        }
    }
}

final class TransferIdentity: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    var validator: String? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}

struct TransferResult {
    let total: Int64
    let validator: String?
}

struct ContentRange {
    let start: Int64?
    let end: Int64?
    let total: Int64?

    static func parse(_ value: String?) -> ContentRange? {
        guard let value, value.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = value.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let total = parts[1] == "*" ? nil : Int64(parts[1])
        if parts[1] != "*", total == nil || total! < 0 { return nil }
        if parts[0] == "*" { return ContentRange(start: nil, end: nil, total: total) }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]),
              start >= 0, end >= start, total == nil || end < total! else { return nil }
        return ContentRange(start: start, end: end, total: total)
    }
}

final class ResumableTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let destination: URL
    private let expectedSize: Int64
    private let progressHandler: @Sendable (Int64, Int64) -> Void
    private let continuation: CheckedContinuation<TransferResult, Error>
    private let previousValidator: String?
    private let identity: TransferIdentity?
    private let boundaryProbe: Bool
    private var validator: String?
    private var total: Int64 = 0
    private var responseEnd: Int64?
    private var handle: FileHandle?
    private var settled = false
    private var startedAt: Int64
    private var received: Int64
    var session: URLSession?
    var rangeHeader: String?

    init(
        destination: URL,
        startOffset: Int64,
        expectedSize: Int64,
        continuation: CheckedContinuation<TransferResult, Error>,
        validator: String?,
        identity: TransferIdentity?,
        boundaryProbe: Bool,
        progressHandler: @escaping @Sendable (Int64, Int64) -> Void
    ) {
        self.destination = destination
        self.startedAt = startOffset
        self.received = startOffset
        self.expectedSize = expectedSize
        self.continuation = continuation
        self.previousValidator = validator
        self.identity = identity
        self.boundaryProbe = boundaryProbe
        self.progressHandler = progressHandler
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(.failure(PikPakError.http(-1)))
            return
        }
        if http.statusCode == 416 {
            let range = ContentRange.parse(http.value(forHTTPHeaderField: "Content-Range"))
            completionHandler(.cancel)
            finish(.failure(TransferFailure.unsatisfiedRange(range?.start == nil ? range?.total : nil)))
            return
        }
        if boundaryProbe {
            completionHandler(.cancel)
            if http.statusCode == 206,
               let range = ContentRange.parse(http.value(forHTTPHeaderField: "Content-Range")),
               range.start == startedAt, range.end == startedAt,
               (expectedSize <= 0 || range.total == expectedSize) {
                finish(.failure(TransferFailure.boundaryAvailable))
            } else {
                finish(.failure(TransferFailure.invalidResponse("边界探测未返回有效结果，已保留原文件")))
            }
            return
        }
        guard http.statusCode == 200 || http.statusCode == 206 else {
            completionHandler(.cancel)
            finish(.failure(PikPakError.http(http.statusCode)))
            return
        }

        do {
            let remoteSize = http.expectedContentLength
            let etag = http.value(forHTTPHeaderField: "ETag")
            validator = (etag?.hasPrefix("W/") == false ? etag : nil) ?? http.value(forHTTPHeaderField: "Last-Modified")
            if let previousValidator, let validator, previousValidator != validator {
                throw TransferFailure.invalidResponse("续传资源已变化，已保留原有文件")
            }
            if let validator { identity?.validator = validator }
            if http.statusCode == 206 {
                if startedAt > 0 && (previousValidator == nil || validator != previousValidator) {
                    throw TransferFailure.invalidResponse("服务器未提供一致的资源标识，无法安全续传；已保留部分文件")
                }
                guard let range = ContentRange.parse(http.value(forHTTPHeaderField: "Content-Range")),
                      let start = range.start, let end = range.end, let fullSize = range.total,
                      start == startedAt, remoteSize < 0 || remoteSize == end - start + 1 else {
                    throw TransferFailure.invalidResponse("服务器返回的续传范围无效")
                }
                total = fullSize
                responseEnd = end + 1
            } else {
                guard startedAt == 0 else {
                    throw TransferFailure.invalidResponse("服务器不支持安全续传，已保留原有文件")
                }
                guard remoteSize > 0 else {
                    throw TransferFailure.invalidResponse("服务器未提供可信的文件大小")
                }
                total = remoteSize
                responseEnd = remoteSize
            }
            if !FileManager.default.fileExists(atPath: destination.path) {
                FileManager.default.createFile(atPath: destination.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: destination)
            if startedAt > 0 { try handle.seekToEnd() }
            else { try handle.truncate(atOffset: 0) }
            self.handle = handle
            progressHandler(received, total)
            completionHandler(.allow)
        } catch {
            completionHandler(.cancel)
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            guard received + Int64(data.count) <= (responseEnd ?? 0) else {
                throw TransferFailure.invalidResponse("服务器返回的数据超出声明范围")
            }
            try handle?.write(contentsOf: data)
            received += Int64(data.count)
            progressHandler(received, total)
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var redirected = request
        if let rangeHeader {
            redirected.setValue(rangeHeader, forHTTPHeaderField: "Range")
        }
        completionHandler(redirected)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        if let error {
            finish(.failure(error))
        } else if received != responseEnd {
            finish(.failure(TransferFailure.invalidResponse("响应数据长度不匹配")))
        } else if received < total {
            finish(.failure(TransferFailure.shortRange(received, total)))
        } else if expectedSize > 0 && total < expectedSize {
            finish(.failure(TransferFailure.shortDeclared(total, expectedSize)))
        } else if expectedSize > 0 && total != expectedSize {
            finish(.failure(TransferFailure.invalidResponse("响应文件大小与原文件不一致")))
        } else {
            finish(.success(TransferResult(total: total, validator: validator ?? previousValidator)))
        }
    }

    private func finish(_ result: Result<TransferResult, Error>) {
        guard !settled else { return }
        settled = true
        session?.finishTasksAndInvalidate()
        session = nil
        continuation.resume(with: result)
    }
}

// Synchronizes cancellation with creation of the URLSession task.
private final class TransferCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    func setTask(_ task: URLSessionTask) {
        lock.lock()
        self.task = task
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { task.cancel() }
        else { task.resume() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}

enum FileTransfer {
    static func download(
        from remote: URL,
        to destination: URL,
        expectedSize: Int64,
        userAgent: String,
        validator: String? = nil,
        identity: TransferIdentity? = nil,
        boundaryProbe: Bool = false,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> TransferResult {
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let existing = MediaIntegrity.fileSize(at: destination)
        let offset = existing
        var request = URLRequest(url: remote)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://mypikpak.com/", forHTTPHeaderField: "Referer")
        if offset > 0 {
            request.setValue(boundaryProbe ? "bytes=\(offset)-\(offset)" : "bytes=\(offset)-", forHTTPHeaderField: "Range")
            if let validator { request.setValue(validator, forHTTPHeaderField: "If-Range") }
        }

        let cancellation = TransferCancellation()
        let result = try await withTaskCancellationHandler {
          try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TransferResult, Error>) in
            let monitor = ResumableTransfer(
                destination: destination,
                startOffset: offset,
                expectedSize: expectedSize,
                continuation: continuation,
                validator: validator,
                identity: identity,
                boundaryProbe: boundaryProbe,
                progressHandler: onProgress
            )
            monitor.rangeHeader = request.value(forHTTPHeaderField: "Range")
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 120
            config.timeoutIntervalForResource = 60 * 60 * 6
            config.httpMaximumConnectionsPerHost = 4
            let session = URLSession(configuration: config, delegate: monitor, delegateQueue: nil)
            monitor.session = session
            cancellation.setTask(session.dataTask(with: request))
          }
        } onCancel: {
            cancellation.cancel()
        }
        try Task.checkCancellation()

        let declared = MediaIntegrity.declaredEnd(at: destination) ?? 0
        guard MediaIntegrity.fileSize(at: destination) == result.total, declared <= result.total else {
            throw TransferFailure.invalidResponse("下载数据与文件声明的长度不一致")
        }
        return result
    }
}

@MainActor
@Observable
final class DownloadManager {
    private(set) var items: [DownloadItem] = []
    var preferTranscoding = false
    var autoFallback = false
    var maxConcurrent = 2

    private let selectSource: @Sendable (String, Bool, Bool) async throws -> DownloadSelection
    private let userAgent: @Sendable () async -> String
    private let retryDelay: @Sendable (UInt64) async throws -> Void
    private var workerTasks: [UUID: Task<Void, Never>] = [:]
    private var runningWorkers: Set<UUID> = []
    private var sourceURLs: [UUID: URL] = [:]
    private var identities: [UUID: TransferIdentity] = [:]
    private var shortBoundaries: [UUID: (offset: Int64, total: Int64)] = [:]
    private let gate: ConcurrencyGate

    convenience init(client: PikPakShareClient) {
        self.init(
            selectSource: { id, prefer, require in
                try await client.downloadSelection(fileId: id, preferTranscoding: prefer, requireTranscoding: require)
            },
            userAgent: { await client.currentUserAgent() },
            retryDelay: { try await Task.sleep(nanoseconds: $0) }
        )
    }

    init(
        selectSource: @escaping @Sendable (String, Bool, Bool) async throws -> DownloadSelection,
        userAgent: @escaping @Sendable () async -> String,
        retryDelay: @escaping @Sendable (UInt64) async throws -> Void
    ) {
        self.selectSource = selectSource
        self.userAgent = userAgent
        self.retryDelay = retryDelay
        self.gate = ConcurrencyGate(limit: 2)
    }

    var activeCount: Int {
        items.filter { $0.status == .downloading || $0.status == .resolving }.count
    }

    var queuedCount: Int {
        items.filter { $0.status == .queued }.count
    }

    func enqueue(_ pending: [PendingDownload], saveRoot: URL) {
        let existing = Set(items.filter { $0.status != .failed && $0.status != .cancelled && !$0.status.canPlay }.map(\.fileId))
        for file in pending {
            if let current = items.first(where: { $0.fileId == file.fileId }) {
                if current.status.canPlay {
                    if let url = current.localURL, MediaIntegrity.isPlayable(at: url) {
                        continue
                    }
                    retry(current, saveRoot: saveRoot)
                    continue
                }
                if existing.contains(file.fileId) { continue }
            }
            let item = DownloadItem(
                fileId: file.fileId,
                fileName: file.fileName,
                relativePath: file.relativePath,
                expectedSize: file.expectedSize
            )
            items.insert(item, at: 0)
            start(item, saveRoot: saveRoot)
        }
    }

    func retry(_ item: DownloadItem, saveRoot: URL) {
        let previous = workerTasks[item.id]
        previous?.cancel()
        item.status = .queued
        item.errorMessage = nil
        item.bytesPerSecond = 0
        start(item, saveRoot: saveRoot, after: previous)
    }

    func cancel(_ item: DownloadItem) {
        workerTasks[item.id]?.cancel()
        if !item.status.canPlay {
            item.status = .cancelled
            item.errorMessage = "已取消"
        }
    }

    func cancelAll() {
        for item in items where !item.status.canPlay {
            cancel(item)
        }
    }

    func clearFinished() {
        items.removeAll { $0.status.isFinished }
    }

    func remove(_ ids: Set<UUID>, deleteFiles: Bool) async -> [String] {
        let selected = items.filter { ids.contains($0.id) }
        let workers = selected.map { item -> Task<Void, Never>? in
            let worker = workerTasks[item.id]
            cancel(item)
            return worker
        }
        for worker in workers { await worker?.value }
        var errors: [String] = []
        for item in selected {
            if deleteFiles, let url = item.localURL {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                    items.removeAll { $0.id == item.id }
                    continue
                }
                if isDirectory.boolValue {
                    errors.append("\(item.fileName): 目标是文件夹，无法删除")
                    continue
                }
                do {
                    try FileManager.default.removeItem(at: url)
                } catch {
                    errors.append("\(item.fileName): \(error.localizedDescription)")
                    continue
                }
            }
            items.removeAll { $0.id == item.id }
        }
        return errors
    }

    private func start(_ item: DownloadItem, saveRoot: URL, after previous: Task<Void, Never>? = nil) {
        item.destinationURL = Self.destination(item: item, saveRoot: saveRoot)
        workerTasks[item.id] = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if Task.isCancelled { return }
            await self.gate.acquire()
            defer {
                Task { await self.gate.release() }
            }
            if Task.isCancelled {
                item.status = .cancelled
                return
            }
            self.runningWorkers.insert(item.id)
            defer { self.runningWorkers.remove(item.id) }
            await self.perform(item, saveRoot: saveRoot)
        }
    }

    private func perform(_ item: DownloadItem, saveRoot: URL) async {
        item.status = .resolving
        let useTranscoding = preferTranscoding
        let useFallback = autoFallback
        var temporaryAlternate: URL?
        defer {
            if let temporaryAlternate {
                try? FileManager.default.removeItem(at: temporaryAlternate)
                item.sourceKind = "original"
                item.didAutoFallback = false
            }
        }
        do {
            let ua = await userAgent()
            let destination = try Self.makeDestination(item: item, saveRoot: saveRoot)
            let stage = item.localURL ?? destination.deletingLastPathComponent()
                .appendingPathComponent(".\(item.id.uuidString).part.\(destination.pathExtension)")
            if item.localURL == nil && FileManager.default.fileExists(atPath: destination.path) {
                throw TransferFailure.invalidResponse("目标文件已存在，无法确认来源；已保留原文件")
            }
            let continuing = item.localURL != nil && MediaIntegrity.fileSize(at: stage) > 0
            let selection: DownloadSelection
            if continuing, let url = sourceURLs[item.id] {
                let kind: DownloadSourceType = item.sourceKind == "transcoded" ? .transcoded : (item.sourceKind == "original" ? .original : .unknown)
                selection = DownloadSelection(url: url, sourceType: kind)
            } else if continuing {
                throw TransferFailure.invalidResponse("无法确认已有部分文件的来源，已保留文件")
            } else {
                selection = try await selectSource(item.fileId, useTranscoding, false)
                sourceURLs[item.id] = selection.url
            }
            try Task.checkCancellation()
            let source = selection.sourceType
            if source != .unknown { item.sourceKind = source == .transcoded ? "transcoded" : "original" }
            else { item.sourceKind = "unknown" }
            if !continuing { item.didAutoFallback = false }
            let expected: Int64 = source == .original ? item.expectedSize : 0
            item.status = .downloading
            item.localURL = stage
            item.receivedBytes = MediaIntegrity.fileSize(at: stage)
            item.totalBytes = expected

            var activeURL = selection.url
            var activeStage = stage
            var activeExpected = expected
            var lastError: Error = TransferFailure.invalidResponse("下载未完成")
            var shortBoundary = shortBoundaries[item.id]
            if let boundary = shortBoundary,
               (boundary.offset != MediaIntegrity.fileSize(at: stage) || boundary.total != expected) {
                shortBoundary = nil
                shortBoundaries[item.id] = nil
            }
            var boundaryFailures = 0
            let identity = identities[item.id] ?? TransferIdentity()
            identities[item.id] = identity
            var activeIdentity = identity
            var finished = false
            var delayNs: UInt64 = 400_000_000
            var attempt = 0
            while attempt < 6 {
                try Task.checkCancellation()
                let startedAt = Date()
                let startBytes = MediaIntegrity.fileSize(at: activeStage)
                do {
                    let result = try await FileTransfer.download(
                        from: activeURL, to: activeStage, expectedSize: activeExpected,
                        userAgent: ua, validator: activeIdentity.validator, identity: activeIdentity,
                        boundaryProbe: useFallback && source == .original && activeStage == stage && shortBoundary?.offset == startBytes
                    ) { [weak item] written, total in
                        Task { @MainActor in
                            guard let item, item.status == .downloading else { return }
                            item.receivedBytes = written
                            item.totalBytes = total
                            let elapsed = Date().timeIntervalSince(startedAt)
                            if elapsed > 0.25 {
                                item.bytesPerSecond = Double(max(0, written - startBytes)) / elapsed
                            }
                        }
                    }
                    item.totalBytes = result.total
                    finished = true
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    lastError = error
                    attempt += 1
                    if case TransferFailure.shortRange(let offset, let total) = error,
                       activeExpected > 0, total == activeExpected, offset < total {
                        shortBoundary = (offset, total)
                        shortBoundaries[item.id] = shortBoundary
                        boundaryFailures = 0
                        NSLog("下载诊断：完整接收短范围 %lld/%lld，等待边界确认", offset, total)
                    } else if case TransferFailure.shortDeclared(let offset, let total) = error,
                              activeExpected > 0, total == activeExpected, offset < total {
                        shortBoundary = (offset, total)
                        shortBoundaries[item.id] = shortBoundary
                        boundaryFailures = 0
                        NSLog("下载诊断：来源声明较小的总长 %lld/%lld，等待边界确认", offset, total)
                    } else if case TransferFailure.unsatisfiedRange(let total) = error,
                              useFallback, source == .original, activeStage == stage,
                              let boundary = shortBoundary, startBytes == boundary.offset,
                              (total == nil || total == boundary.offset || total == boundary.total) {
                        boundaryFailures += 1
                        NSLog("下载诊断：边界续传返回 416，确认 %d/2", boundaryFailures)
                    } else if case TransferFailure.boundaryAvailable = error {
                        shortBoundary = nil
                        shortBoundaries[item.id] = nil
                        boundaryFailures = 0
                        NSLog("下载诊断：边界可访问，不切换转码来源")
                    } else {
                        boundaryFailures = 0
                        if case TransferFailure.invalidResponse = error {
                            shortBoundary = nil
                            shortBoundaries[item.id] = nil
                        }
                        NSLog("下载诊断：未满足换源确认条件，继续原源重试")
                    }
                    if useFallback, source == .original, activeStage == stage, boundaryFailures >= 2 {
                        do {
                            let alternate = try await selectSource(item.fileId, true, true)
                            try Task.checkCancellation()
                            guard alternate.url != selection.url else {
                                throw TransferFailure.invalidResponse("转码地址与原始地址相同")
                            }
                            NSLog("下载诊断：边界多次不可获取，切换转码来源")
                            shortBoundaries[item.id] = nil
                            activeURL = alternate.url
                            activeStage = destination.deletingLastPathComponent()
                                .appendingPathComponent(".\(item.id.uuidString).transcoded.part.\(destination.pathExtension)")
                            temporaryAlternate = activeStage
                            activeExpected = 0
                            activeIdentity = TransferIdentity()
                            item.sourceKind = "transcoded"
                            item.didAutoFallback = true
                            item.receivedBytes = 0
                            item.totalBytes = 0
                            attempt = 0
                            continue
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            lastError = TransferFailure.invalidResponse("当前原始来源疑似不完整，无法取得可用的转码来源")
                            break
                        }
                    }
                    if attempt >= 6 { break }
                    try await retryDelay(delayNs)
                    delayNs = min(delayNs * 2, 8_000_000_000)
                }
            }
            try Task.checkCancellation()
            item.bytesPerSecond = 0
            if finished {
                guard !FileManager.default.fileExists(atPath: destination.path) else {
                    if activeStage != stage { temporaryAlternate = nil }
                    throw TransferFailure.invalidResponse("目标文件已存在，下载文件已保留在 \(activeStage.path)")
                }
                do {
                    try FileManager.default.moveItem(at: activeStage, to: destination)
                } catch {
                    if activeStage != stage { temporaryAlternate = nil }
                    throw TransferFailure.invalidResponse("无法保存目标文件，下载文件已保留在 \(activeStage.path)：\(error.localizedDescription)")
                }
                if activeStage != stage {
                    temporaryAlternate = nil
                    try? FileManager.default.removeItem(at: stage)
                }
                item.localURL = destination
                item.receivedBytes = MediaIntegrity.fileSize(at: destination)
                item.totalBytes = item.receivedBytes
                item.status = .completed
                item.errorMessage = nil
            } else {
                if activeStage != stage {
                    try? FileManager.default.removeItem(at: activeStage)
                    item.sourceKind = "original"
                    item.didAutoFallback = false
                }
                item.localURL = stage
                item.receivedBytes = MediaIntegrity.fileSize(at: stage)
                item.totalBytes = max(item.receivedBytes, expected)
                if MediaIntegrity.isPlayable(at: stage) {
                    item.status = .partial
                    item.errorMessage = "下载未完成，已保留 \(PathUtil.formatBytes(item.receivedBytes)) / \(PathUtil.formatBytes(item.totalBytes))，播放状态未知。\(lastError.localizedDescription)"
                    if useFallback, source == .original, shortBoundary != nil {
                        item.errorMessage? += "；自动换源未触发：边界确认不足"
                    }
                } else {
                    throw lastError
                }
            }
        } catch is CancellationError {
            item.status = .cancelled
        } catch {
            item.status = .failed
            item.errorMessage = error.localizedDescription
            item.retryCount += 1
        }
    }

    static func destination(item: DownloadItem, saveRoot: URL) -> URL {
        let relative = item.relativePath
            .split(separator: "/")
            .map { PathUtil.sanitize(String($0)) }
            .joined(separator: "/")
        let folder = relative.isEmpty ? saveRoot : saveRoot.appendingPathComponent(relative, isDirectory: true)
        return folder.appendingPathComponent(PathUtil.sanitize(item.fileName))
    }

    static func makeDestination(item: DownloadItem, saveRoot: URL) throws -> URL {
        let url = destination(item: item, saveRoot: saveRoot)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return url
    }
}
