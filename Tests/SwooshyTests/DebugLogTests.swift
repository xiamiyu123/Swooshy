import Foundation
import Testing
@testable import Swooshy

struct DebugLogTests {
    @Test
    func distinguishesSubsecondEventsAndIdentifiesWriterProcess() async throws {
        let directory = try makeTemporaryLogDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let sink = DebugLogFileSink(logDirectoryURL: directory)
        let second = Date(timeIntervalSince1970: 1_800_000_000)
        await sink.append(level: "DEBUG", channel: "windows", message: "first", date: second.addingTimeInterval(0.125))
        await sink.append(level: "DEBUG", channel: "windows", message: "second", date: second.addingTimeInterval(0.875))

        let contents = try String(contentsOf: directory.appendingPathComponent("debug.log"), encoding: .utf8)
        let lines = contents.split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].contains(".125Z [DEBUG] [windows] [pid=\(ProcessInfo.processInfo.processIdentifier)] first"))
        #expect(lines[1].contains(".875Z [DEBUG] [windows] [pid=\(ProcessInfo.processInfo.processIdentifier)] second"))
    }

    @Test
    func rotatesOversizedCurrentLogBeforeWriting() async throws {
        let directory = try makeTemporaryLogDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let currentLogURL = directory.appendingPathComponent("debug.log")
        try write(String(repeating: "x", count: 5 * 1024 * 1024 + 1), to: currentLogURL)

        let sink = DebugLogFileSink(logDirectoryURL: directory)
        await sink.append(level: "INFO", channel: "tests", message: "hello")
        await sink.append(level: "INFO", channel: "tests", message: "still-current")

        let currentLogContents = try String(contentsOf: currentLogURL, encoding: .utf8)
        #expect(currentLogContents.contains("hello"))
        #expect(currentLogContents.contains("still-current"))

        let archives = archivedLogURLs(in: directory)
        #expect(archives.count == 1)

        let archiveSize = try fileSize(for: archives[0])
        #expect(archiveSize > 5 * 1024 * 1024)
    }

    @Test
    func prunesExpiredArchivesAndKeepsOnlyRecentHistory() async throws {
        let directory = try makeTemporaryLogDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let currentLogURL = directory.appendingPathComponent("debug.log")
        try write("seed", to: currentLogURL)

        let now = Date()
        for index in 0..<12 {
            let archiveURL = directory.appendingPathComponent("debug-archive-\(index).log")
            try write("archive-\(index)", to: archiveURL)
            try setModificationDate(now.addingTimeInterval(TimeInterval(-(index + 1) * 60 * 60)), for: archiveURL)
        }

        let expiredArchiveURL = directory.appendingPathComponent("debug-expired.log")
        try write("expired", to: expiredArchiveURL)
        try setModificationDate(now.addingTimeInterval(-(8 * 24 * 60 * 60)), for: expiredArchiveURL)

        let sink = DebugLogFileSink(logDirectoryURL: directory)
        await sink.append(level: "INFO", channel: "tests", message: "cleanup")

        let archives = archivedLogURLs(in: directory)
        #expect(archives.count == 10)
        #expect(!archives.contains(expiredArchiveURL))
        let expectedNames = Set((0..<10).map { "debug-archive-\($0).log" })
        #expect(Set(archives.map(\.lastPathComponent)) == expectedNames)
        #expect(!archives.contains { $0.lastPathComponent == "debug-archive-10.log" || $0.lastPathComponent == "debug-archive-11.log" })
    }

    @Test
    func fileWriterPreservesAppendOrder() async throws {
        let directory = try makeTemporaryLogDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let currentLogURL = directory.appendingPathComponent("debug.log")
        let writer = DebugLogFileWriter(fileSink: DebugLogFileSink(logDirectoryURL: directory))

        for index in 0..<100 {
            writer.append(level: "INFO", channel: "tests", message: "message-\(index)")
        }
        await writer.flush()

        let contents = try String(contentsOf: currentLogURL, encoding: .utf8)
        let lines = contents.split(separator: "\n")

        #expect(lines.count == 100)
        #expect(
            lines.enumerated().allSatisfy { index, line in
                line.hasSuffix("message-\(index)")
            }
        )
    }

    @Test
    func reopensCurrentLogAfterExternalRotation() async throws {
        let directory = try makeTemporaryLogDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let currentLogURL = directory.appendingPathComponent("debug.log")
        let sink = DebugLogFileSink(logDirectoryURL: directory)
        await sink.append(level: "INFO", channel: "tests", message: "before-rotation")

        // Simulate another running instance rotating the log from under us.
        let externalArchiveURL = directory.appendingPathComponent("debug-external.log")
        try FileManager.default.moveItem(at: currentLogURL, to: externalArchiveURL)

        await sink.append(level: "INFO", channel: "tests", message: "after-rotation")

        let currentLogContents = try String(contentsOf: currentLogURL, encoding: .utf8)
        #expect(currentLogContents.contains("after-rotation"))

        let archiveContents = try String(contentsOf: externalArchiveURL, encoding: .utf8)
        #expect(archiveContents.contains("before-rotation"))
        #expect(!archiveContents.contains("after-rotation"))
    }

    @Test
    func reopensCurrentLogAfterExternalReplacement() async throws {
        let directory = try makeTemporaryLogDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let currentLogURL = directory.appendingPathComponent("debug.log")
        let sink = DebugLogFileSink(logDirectoryURL: directory)
        await sink.append(level: "INFO", channel: "tests", message: "before-replacement")

        // Simulate another instance rotating debug.log and starting a new one.
        let externalArchiveURL = directory.appendingPathComponent("debug-external.log")
        try FileManager.default.moveItem(at: currentLogURL, to: externalArchiveURL)
        try write("replacement-seed\n", to: currentLogURL)

        await sink.append(level: "INFO", channel: "tests", message: "after-replacement")

        let currentLogContents = try String(contentsOf: currentLogURL, encoding: .utf8)
        #expect(currentLogContents.contains("replacement-seed"))
        #expect(currentLogContents.contains("after-replacement"))

        let archiveContents = try String(contentsOf: externalArchiveURL, encoding: .utf8)
        #expect(!archiveContents.contains("after-replacement"))
    }

    @Test
    func rotationPrunesExcessArchivesImmediatelyWithoutWaitingForMaintenanceInterval() async throws {
        let directory = try makeTemporaryLogDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let now = Date()
        for index in 0..<11 {
            let archiveURL = directory.appendingPathComponent("debug-existing-\(String(format: "%02d", index)).log")
            try write("archive-\(index)", to: archiveURL)
            try setModificationDate(now.addingTimeInterval(TimeInterval(-100 + index)), for: archiveURL)
        }

        let sink = DebugLogFileSink(logDirectoryURL: directory)
        await sink.append(level: "INFO", channel: "tests", message: "trigger-maintenance", date: now)

        let currentLogURL = directory.appendingPathComponent("debug.log")
        try write(String(repeating: "z", count: 5 * 1024 * 1024 + 1), to: currentLogURL)
        await sink.append(level: "INFO", channel: "tests", message: "after-rotation", date: now.addingTimeInterval(1))

        let archives = archivedLogURLs(in: directory)
        #expect(archives.count == 10)
    }

    @Test
    func debugLogSkipsMessageEvaluationWhenDisabledAndForwardsWhenEnabled() {
        final class LogRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(String, String, String)] = []

            func append(_ item: (String, String, String)) {
                lock.lock()
                defer { lock.unlock() }
                items.append(item)
            }

            var snapshot: [(String, String, String)] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }

        var evaluated = false
        let recorder = LogRecorder()

        DebugLog.withTestingOverrides(
            isEnabled: false,
            onWrite: { recorder.append(($0, $1, $2)) }
        ) {
            #expect(!DebugLog.isEnabled)
            DebugLog.debug(DebugLog.app, { evaluated = true; return "hidden" }())
        }
        #expect(!evaluated)
        #expect(recorder.snapshot.isEmpty)

        DebugLog.withTestingOverrides(
            isEnabled: true,
            onWrite: { recorder.append(($0, $1, $2)) }
        ) {
            #expect(DebugLog.isEnabled)
            DebugLog.info(DebugLog.windows, "visible")
        }
        let captured = recorder.snapshot
        #expect(captured.count == 1)
        #expect(captured[0].0 == "INFO")
        #expect(captured[0].1 == "windows")
        #expect(captured[0].2 == "visible")
    }
}

private func makeTemporaryLogDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("Swooshy.DebugLogTests.\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func write(_ string: String, to url: URL) throws {
    try string.data(using: .utf8)!.write(to: url)
}

private func setModificationDate(_ date: Date, for url: URL) throws {
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
}

private func archivedLogURLs(in directory: URL) -> [URL] {
    guard let contents = try? FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: nil
    ) else {
        return []
    }

    return contents.filter { url in
        url.lastPathComponent.hasPrefix("debug-") && url.pathExtension == "log"
    }
}

private func modificationDate(for url: URL) throws -> Date? {
    let values = try url.resourceValues(forKeys: [.contentModificationDateKey])
    return values.contentModificationDate
}

private func fileSize(for url: URL) throws -> Int64 {
    let values = try url.resourceValues(forKeys: [.fileSizeKey])
    return Int64(values.fileSize ?? 0)
}
