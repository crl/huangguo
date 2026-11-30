import Foundation

private enum TestError: Error { case failed(String) }
private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestError.failed(message) }
}

private actor SelectionLog {
    private var calls: [(String, Bool, Bool)] = []
    func record(_ id: String, _ prefer: Bool, _ require: Bool) { calls.append((id, prefer, require)) }
    func snapshot() -> [(String, Bool, Bool)] { calls }
}

@main
struct DownloadTests {
    static func main() async {
        do {
            try parserTests()
            guard CommandLine.arguments.count == 2, let port = Int(CommandLine.arguments[1]) else {
                throw TestError.failed("expected fixture server port")
            }
            try await transferTests(port: port)
            try await managerTests(port: port)
            print("All download tests passed")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    static func parserTests() throws {
        let cases: [(String, Int64?, Int64?, Int64?)] = [
            ("bytes 5-25/26", 5, 25, 26),
            ("bytes 0-0/1", 0, 0, 1),
            ("bytes 5-9/*", 5, 9, nil),
            ("bytes */26", nil, nil, 26),
            ("bytes */*", nil, nil, nil),
            ("BYTES 1-2/3", 1, 2, 3)
        ]
        for (input, start, end, total) in cases {
            guard let result = ContentRange.parse(input) else { throw TestError.failed("rejected \(input)") }
            try check(result.start == start && result.end == end && result.total == total, "wrong parse for \(input)")
        }
        let invalid = ["", "items 0-1/2", "bytes 2-1/3", "bytes 0-3/3", "bytes -1-2/3", "bytes 0-1/-3", "bytes 0-1/", "bytes 0-1/3/4", "bytes 0-9223372036854775808/*"]
        try check(ContentRange.parse(nil) == nil, "nil range accepted")
        for input in invalid { try check(ContentRange.parse(input) == nil, "accepted invalid range \(input)") }
        print("PASS Content-Range parser")
    }

    static func transferTests(port: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("huangguo-download-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let prefix = Data("abcde".utf8)
        let full = Data("abcdefghijklmnopqrstuvwxyz".utf8)
        func run(_ path: String, initial: Data? = nil, validator: String? = nil, expected: Int64 = 26) async throws -> (TransferResult, URL) {
            let destination = root.appendingPathComponent(UUID().uuidString)
            if let initial { try initial.write(to: destination) }
            let result = try await FileTransfer.download(from: URL(string: "http://127.0.0.1:\(port)\(path)")!, to: destination, expectedSize: expected, userAgent: "tests", validator: validator, onProgress: { _, _ in })
            return (result, destination)
        }
        func rejected(_ path: String, checkError: (Error) -> Bool) async throws {
            let destination = root.appendingPathComponent(UUID().uuidString)
            try prefix.write(to: destination)
            do {
                _ = try await FileTransfer.download(from: URL(string: "http://127.0.0.1:\(port)\(path)")!, to: destination, expectedSize: 26, userAgent: "tests", validator: "\"v1\"", onProgress: { _, _ in })
                throw TestError.failed("\(path) unexpectedly succeeded")
            } catch {
                guard checkError(error) else { throw TestError.failed("\(path) wrong error: \(error)") }
            }
            try check(tryData(destination) == prefix, "\(path) modified existing file")
        }
        let (complete, completeFile) = try await run("/full")
        try check(complete.total == 26 && complete.validator == "\"v1\"" && tryData(completeFile) == full, "full download and validator")
        let (transcoded, transcodedFile) = try await run("/full", expected: 0)
        try check(transcoded.total == 26 && tryData(transcodedFile) == full, "transcoded response size")
        do {
            _ = try await run("/resume", initial: prefix)
            throw TestError.failed("resume without validator unexpectedly succeeded")
        } catch TransferFailure.invalidResponse { }
        let (resumed, resumedFile) = try await run("/resume", initial: prefix, validator: "\"v1\"")
        try check(resumed.total == 26 && tryData(resumedFile) == full, "resume download")
        let (_, validatedFile) = try await run("/validator", initial: prefix, validator: "\"v1\"")
        try check(tryData(validatedFile) == full, "If-Range resume")
        let (_, redirectedFile) = try await run("/redirect", initial: prefix, validator: "\"v1\"")
        try check(tryData(redirectedFile) == full, "redirect preserves Range and If-Range")
        do {
            _ = try await run("/changed-validator", initial: prefix, validator: "\"v1\"")
            throw TestError.failed("changed validator unexpectedly succeeded")
        } catch TransferFailure.invalidResponse { }
        let invalid: (Error) -> Bool = { if case TransferFailure.invalidResponse = $0 { return true }; return false }
        for path in ["/full", "/wrong-start", "/missing-range", "/bad-length"] {
            try await rejected(path, checkError: invalid)
        }
        try await rejected("/416") { if case TransferFailure.unsatisfiedRange(26) = $0 { return true }; return false }
        let shortFile = root.appendingPathComponent("short")
        try prefix.write(to: shortFile)
        do {
            _ = try await FileTransfer.download(from: URL(string: "http://127.0.0.1:\(port)/short")!, to: shortFile, expectedSize: 26, userAgent: "tests", validator: "\"v1\"", onProgress: { _, _ in })
            throw TestError.failed("short range unexpectedly succeeded")
        } catch TransferFailure.shortRange(let received, let total) {
            try check(received == 10 && total == 26, "wrong short range sizes")
        }
        try check(tryData(shortFile) == Data("abcdefghij".utf8), "short range not retained")
        do {
            _ = try await run("/unknown")
            throw TestError.failed("unknown length unexpectedly succeeded")
        } catch TransferFailure.invalidResponse { }
        print("PASS HTTP transfer scenarios")
    }

    @MainActor
    static func managerTests(port: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("huangguo-manager-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = "http://127.0.0.1:\(port)/manager/"
        let prefix = Data("abcdefghij".utf8)
        let alternate = Data("transcoded-content".utf8)

        // The second item verifies that a failed or fallback worker releases the queue.
        for (scenario, fallback, alternateMode, expectFallback) in [
            ("boundary", true, "success", true),
            ("total", true, "success", true),
            ("no-header", true, "success", true),
            ("no-validator", true, "success", true),
            ("network", true, "success", false),
            ("boundary", false, "success", false),
            ("boundary", true, "missing", false),
            ("boundary", true, "failure", false),
            ("short200-boundary", true, "success", true),
            ("short200-total", true, "success", true),
            ("short200-no-header", true, "success", true)
        ] {
            let caseName = "\(scenario)-\(fallback)-\(alternateMode)"
            let folder = root.appendingPathComponent(UUID().uuidString)
            let log = SelectionLog()
            let manager = DownloadManager(selectSource: { id, prefer, require in
                await log.record(id, prefer, require)
                if id == "queue" {
                    return DownloadSelection(url: URL(string: "http://127.0.0.1:\(port)/full")!, sourceType: .original)
                }
                if require {
                    if alternateMode == "missing" { throw TestError.failed("no transcoding") }
                    let path = alternateMode == "failure" ? "alternate-fail" : "alternate"
                    return DownloadSelection(url: URL(string: base + path)!, sourceType: .transcoded)
                }
                return DownloadSelection(url: URL(string: base + scenario)!, sourceType: .original)
            }, userAgent: { "manager-tests" }, retryDelay: { _ in try Task.checkCancellation() })
            manager.autoFallback = fallback
            manager.enqueue([
                PendingDownload(fileId: "subject", fileName: "subject.bin", relativePath: "", expectedSize: 26),
                PendingDownload(fileId: "queue", fileName: "queue.bin", relativePath: "", expectedSize: 26)
            ], saveRoot: folder)
            let deadline = Date().addingTimeInterval(10)
            while manager.items.contains(where: { $0.status == .queued || $0.status == .resolving || $0.status == .downloading }) && Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            guard let subject = manager.items.first(where: { $0.fileId == "subject" }),
                  let queued = manager.items.first(where: { $0.fileId == "queue" }) else {
                throw TestError.failed("\(caseName): queue items missing")
            }
            try check(manager.items.count == 2 && manager.activeCount == 0 && manager.queuedCount == 0, "\(caseName): queue did not settle")
            try check(queued.status == .completed && queued.localURL.flatMap(tryData) == Data("abcdefghijklmnopqrstuvwxyz".utf8), "\(caseName): queued download failed")
            let calls = await log.snapshot().filter { $0.0 == "subject" }
            let fallbackCalls = calls.filter { $0.2 }
            let shouldRequestAlternate = scenario != "network" && fallback
            try check(calls.first.map { !$0.1 && !$0.2 } == true, "\(caseName): initial selection flags")
            try check(fallbackCalls.count == (shouldRequestAlternate ? 1 : 0), "\(caseName): unexpected fallback selection count \(fallbackCalls.count)")
            if shouldRequestAlternate { try check(fallbackCalls[0].1, "\(caseName): fallback did not request transcoding") }
            let destination = folder.appendingPathComponent("subject.bin")
            if expectFallback {
                try check(subject.status == .completed && subject.didAutoFallback && subject.sourceKind == "transcoded", "\(caseName): fallback status")
                try check(subject.localURL == destination && tryData(destination) == alternate, "\(caseName): alternate output")
                try check(subject.receivedBytes == Int64(alternate.count) && subject.totalBytes == Int64(alternate.count), "\(caseName): alternate byte counts")
            } else {
                try check(subject.status == .failed && !subject.didAutoFallback && subject.sourceKind == "original", "\(caseName): expected original failure, got \(subject.status)")
                try check(subject.errorMessage != nil && subject.retryCount == 1, "\(caseName): failure details")
                try check(!FileManager.default.fileExists(atPath: destination.path), "\(caseName): published incomplete output")
                if scenario != "network" {
                    try check(subject.localURL.flatMap(tryData) == prefix, "\(caseName): original partial not preserved")
                }
            }
            let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            try check(!files.contains(where: { $0.contains("transcoded.part") }), "\(caseName): alternate staging file leaked")
            if expectFallback { try check(!files.contains(where: { $0.contains(".part.") }), "\(caseName): original staging file leaked") }
            print("PASS manager \(caseName)")
        }
    }

    static func tryData(_ url: URL) -> Data? { try? Data(contentsOf: url) }
}
