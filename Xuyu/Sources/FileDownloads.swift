import CryptoKit
import Foundation
import Observation
import SwiftUI
import UIKit

/// A versioned, account-isolated download. No access token is stored in
/// taskDescription; URLSession owns the authenticated request.
struct FileDownloadSpec: Codable, Hashable, Identifiable, Sendable {
    let scope: String
    let key: String
    let name: String
    let title: String
    let path: String
    let expectedBytes: Int64

    var id: String { scope + "/" + key }

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func accountScope(_ config: APIConfig) -> String {
        // Credential fingerprint prevents an old or switched account from
        // discovering another account's cached files.
        digest((config.v1Root ?? config.baseURL) + "\u{1f}" +
               config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func safeName(_ value: String) -> String {
        let bad = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        var name = value.components(separatedBy: bad).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == "." || name == ".." { name = "file" }
        if name.utf8.count > 180 {
            var ext = ""
            for char in (name as NSString).pathExtension {
                if (ext + String(char)).utf8.count > 40 { break }
                ext.append(char)
            }
            var stem = ""
            for char in (name as NSString).deletingPathExtension {
                if (stem + String(char)).utf8.count > 130 { break }
                stem.append(char)
            }
            name = (stem.isEmpty ? "file" : stem) + (ext.isEmpty ? "" : "." + ext)
        }
        return name
    }

    init(config: APIConfig, identity: String, name: String, title: String, path: String, expectedBytes: Int64) {
        scope = Self.accountScope(config)
        key = Self.digest(identity + "\u{1f}" + name)
        self.name = Self.safeName(name)
        self.title = title
        self.path = path
        self.expectedBytes = max(0, expectedBytes)
    }

    static func attachment(_ file: FileAttachment, config: APIConfig) -> Self {
        Self(config: config, identity: "attachment:\(file.id):\(file.contentRev ?? 1):\(file.size)",
             name: file.name, title: file.displayTitle, path: file.url, expectedBytes: Int64(file.size))
    }

    static func workspace(_ file: WorkspaceFileItem, conversationID: String, config: APIConfig) -> Self {
        // Query values must escape &, +, ? and # (not merely urlQueryAllowed).
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let path = file.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? file.path
        return Self(config: config,
                    identity: "workspace:\(conversationID):\(file.path):\(file.modifiedAt):\(file.size)",
                    name: file.name, title: file.name,
                    path: "/conversations/\(conversationID)/workspace-file?path=\(path)",
                    expectedBytes: file.size)
    }

    var valid: Bool {
        func hex(_ s: String) -> Bool {
            s.count == 64 && s.allSatisfy { "0123456789abcdef".contains($0) }
        }
        return hex(scope) && hex(key) && name == Self.safeName(name)
    }
}

struct FileDownloadRecord: Identifiable, Sendable {
    enum Phase: Equatable, Sendable { case downloading, ready, failed }
    let spec: FileDownloadSpec
    var phase: Phase
    var received: Int64 = 0
    var total: Int64 = 0
    var error: String? = nil
    var id: String { spec.id }
    var fraction: Double? {
        guard total > 0 else { return nil }
        return min(1, max(0, Double(received) / Double(total)))
    }
}

private enum FileDownloadError: LocalizedError {
    case failed(String)
    var errorDescription: String? {
        switch self { case .failed(let message): return message }
    }
}

/// One system-managed background URLSession for every attachment/workspace file.
/// View cancellation stops only its waiter, never the shared transfer.
@MainActor
@Observable
final class FileDownloadManager {
    static let shared = FileDownloadManager()
    nonisolated static let sessionIdentifier = "app.xuyu.chat.file-downloads.v1"

    private(set) var records: [String: FileDownloadRecord] = [:]
    @ObservationIgnored private var tasks: [String: URLSessionDownloadTask] = [:]
    @ObservationIgnored private var resumes: [String: Data] = [:]
    @ObservationIgnored private var resumedTaskIDs: Set<Int> = []
    @ObservationIgnored private var lastProgress: [String: Date] = [:]
    @ObservationIgnored private var sessionStorage: URLSession?
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundCompletion: (() -> Void)?
    @ObservationIgnored private var delegate = FileTransferDelegate()

    private init() {}

    nonisolated static var cacheRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XuyuDownloads", isDirectory: true)
    }

    nonisolated static func destination(_ spec: FileDownloadSpec) -> URL {
        cacheRoot.appendingPathComponent(spec.scope, isDirectory: true)
            .appendingPathComponent(spec.key, isDirectory: true)
            .appendingPathComponent("payload", isDirectory: true)
            .appendingPathComponent(spec.name, isDirectory: false)
    }

    nonisolated static func manifestURL(_ spec: FileDownloadSpec) -> URL {
        destination(spec).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("download.json")
    }

    nonisolated static func cachedURL(_ spec: FileDownloadSpec) -> URL? {
        guard spec.valid else { return nil }
        let url = destination(spec)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else { return nil }
        if spec.expectedBytes > 0 && Int64(values.fileSize ?? -1) != spec.expectedBytes { return nil }
        return url
    }

    private var session: URLSession {
        if let sessionStorage { return sessionStorage }
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 24 * 60 * 60
        config.httpMaximumConnectionsPerHost = 3
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let created = URLSession(configuration: config, delegate: delegate, delegateQueue: .main)
        sessionStorage = created
        return created
    }

    func activate() {
        guard restoreTask == nil else { return }
        let session = self.session
        restoreTask = Task { @MainActor in
            for task in await session.allTasks {
                guard let task = task as? URLSessionDownloadTask,
                      task.state != .completed, task.state != .canceling,
                      let spec = Self.decode(task), Self.cachedURL(spec) == nil else { continue }
                if tasks[spec.id] == nil {
                    tasks[spec.id] = task
                    records[spec.id] = FileDownloadRecord(spec: spec, phase: .downloading,
                        received: max(0, task.countOfBytesReceived),
                        total: max(spec.expectedBytes, task.countOfBytesExpectedToReceive))
                    if task.state == .suspended { task.resume() }
                }
            }
        }
    }

    func reconnect(completion: @escaping () -> Void) {
        backgroundCompletion = completion
        _ = session
        activate()
    }

    func finishBackgroundEvents() {
        let completion = backgroundCompletion
        backgroundCompletion = nil
        completion?()
    }

    nonisolated static func taskMetadataURL(_ task: URLSessionTask) -> URL {
        cacheRoot.appendingPathComponent("_transfers", isDirectory: true)
            .appendingPathComponent("\(task.taskIdentifier).json")
    }

    nonisolated static func decode(_ task: URLSessionTask) -> FileDownloadSpec? {
        let data = task.taskDescription?.data(using: .utf8) ?? (try? Data(contentsOf: taskMetadataURL(task)))
        guard let data, let spec = try? JSONDecoder().decode(FileDownloadSpec.self, from: data),
              spec.valid else { return nil }
        return spec
    }

    private func register(_ task: URLSessionDownloadTask, spec: FileDownloadSpec) throws {
        let data = try JSONEncoder().encode(spec)
        task.taskDescription = String(data: data, encoding: .utf8)
        // Some background reattachments do not preserve taskDescription.
        // Keep a token-free backup keyed by the background session's task ID.
        let metadata = Self.taskMetadataURL(task)
        var root = Self.cacheRoot
        try FileManager.default.createDirectory(at: metadata.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var backup = URLResourceValues()
        backup.isExcludedFromBackup = true
        try? root.setResourceValues(backup)
        try data.write(to: metadata, options: .atomic)
    }

    func status(_ spec: FileDownloadSpec) -> FileDownloadRecord? {
        let record = records[spec.id] // observe progress, including cache invalidation
        if Self.cachedURL(spec) != nil {
            return FileDownloadRecord(spec: spec, phase: .ready,
                received: spec.expectedBytes, total: spec.expectedBytes)
        }
        return record?.phase == .ready ? nil : record
    }

    func download(_ spec: FileDownloadSpec, config: APIConfig) async throws -> URL {
        guard config.hasAccessCode, spec.scope == FileDownloadSpec.accountScope(config), spec.valid else {
            throw APIError.notConfigured
        }
        if let cached = Self.cachedURL(spec) { return cached }
        activate()
        await restoreTask?.value
        if let cached = Self.cachedURL(spec) { return cached }
        if tasks[spec.id] == nil {
            var request = try BackendAPI.request("GET", spec.path, config: config)
            request.timeoutInterval = 180
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let task: URLSessionDownloadTask
            if let resume = resumes.removeValue(forKey: spec.id) {
                task = session.downloadTask(withResumeData: resume)
                resumedTaskIDs.insert(task.taskIdentifier)
            } else {
                task = session.downloadTask(with: request)
            }
            do { try register(task, spec: spec) }
            catch {
                task.cancel()
                throw error
            }
            tasks[spec.id] = task
            records[spec.id] = FileDownloadRecord(spec: spec, phase: .downloading, total: spec.expectedBytes)
            task.resume()
        }

        // Multiple views can await the same transfer. Cancellation of this wait
        // is deliberately independent from the URLSessionDownloadTask.
        while true {
            try Task.checkCancellation()
            if let cached = Self.cachedURL(spec) { return cached }
            if let record = records[spec.id], record.phase == .failed {
                throw FileDownloadError.failed(record.error ?? "下载失败，请重试。")
            }
            if tasks[spec.id] == nil {
                throw FileDownloadError.failed("下载未完成，请重试。")
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    func progress(_ task: URLSessionDownloadTask, received: Int64, expected: Int64) {
        guard let spec = Self.decode(task), Self.cachedURL(spec) == nil else { return }
        if let existing = tasks[spec.id], existing.taskIdentifier != task.taskIdentifier { return }
        tasks[spec.id] = task
        let now = Date()
        if let previous = lastProgress[spec.id], now.timeIntervalSince(previous) < 0.25 { return }
        lastProgress[spec.id] = now
        records[spec.id] = FileDownloadRecord(spec: spec, phase: .downloading,
            received: max(0, received), total: expected > 0 ? expected : spec.expectedBytes)
    }

    /// The temporary system download file must be moved within the delegate call.
    func finish(_ task: URLSessionDownloadTask, location: URL) {
        guard let spec = Self.decode(task) else { return }
        if let existing = tasks[spec.id], existing.taskIdentifier != task.taskIdentifier { return }
        do {
            guard let response = task.response as? HTTPURLResponse else { throw APIError.badResponse }
            guard (200..<300).contains(response.statusCode) else {
                throw APIError.http(response.statusCode, "下载文件失败")
            }
            let values = try location.resourceValues(forKeys: [.fileSizeKey])
            let size = Int64(values.fileSize ?? -1)
            guard size >= 0, spec.expectedBytes == 0 || size == spec.expectedBytes else {
                throw FileDownloadError.failed("文件大小已变化，请刷新文件列表后重试。")
            }
            if response.statusCode == 200, response.expectedContentLength >= 0,
               response.expectedContentLength != size {
                throw FileDownloadError.failed("文件尚未完整下载，请重试。")
            }
            if response.statusCode == 206,
               let range = response.value(forHTTPHeaderField: "Content-Range"),
               let last = range.split(separator: "/").last, let total = Int64(last), total != size {
                throw FileDownloadError.failed("断点下载不完整，请重试。")
            }
            let dest = Self.destination(spec)
            var base = Self.cacheRoot
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var backup = URLResourceValues()
            backup.isExcludedFromBackup = true
            try? base.setResourceValues(backup)
            if FileManager.default.fileExists(atPath: dest.path) {
                _ = try FileManager.default.replaceItemAt(dest, withItemAt: location)
            } else {
                try FileManager.default.moveItem(at: location, to: dest)
            }
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: dest.path)
            // Keep a tiny token-free manifest so cached downloads are listed
            // again after relaunch, not just when revisiting the original chat.
            if let manifest = try? JSONEncoder().encode(spec) {
                try? manifest.write(to: Self.manifestURL(spec), options: .atomic)
            }
            records[spec.id] = FileDownloadRecord(spec: spec, phase: .ready, received: size, total: size)
            resumes[spec.id] = nil
        } catch {
            records[spec.id] = FileDownloadRecord(spec: spec, phase: .failed,
                total: spec.expectedBytes, error: error.localizedDescription)
            resumes[spec.id] = nil
        }
        tasks[spec.id] = nil
        lastProgress[spec.id] = nil
    }

    func complete(_ task: URLSessionTask, error: Error?) {
        defer { try? FileManager.default.removeItem(at: Self.taskMetadataURL(task)) }
        guard let spec = Self.decode(task) else { return }
        let wasResumed = resumedTaskIDs.remove(task.taskIdentifier) != nil
        if let existing = tasks[spec.id], existing.taskIdentifier != task.taskIdentifier { return }
        if let error, Self.cachedURL(spec) == nil {
            if !wasResumed,
               let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                resumes[spec.id] = data
            }
            records[spec.id] = FileDownloadRecord(spec: spec, phase: .failed,
                total: spec.expectedBytes, error: error.localizedDescription)
        } else if records[spec.id]?.phase != .ready && records[spec.id]?.phase != .failed {
            if let url = Self.cachedURL(spec) {
                let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int(spec.expectedBytes))
                records[spec.id] = FileDownloadRecord(spec: spec, phase: .ready, received: size, total: size)
            } else {
                records[spec.id] = FileDownloadRecord(spec: spec, phase: .failed,
                    total: spec.expectedBytes, error: "下载未完成，请重试。")
            }
        }
        tasks[spec.id] = nil
        lastProgress[spec.id] = nil
    }

    func records(for config: APIConfig) -> [FileDownloadRecord] {
        let scope = FileDownloadSpec.accountScope(config)
        return records.values.filter { $0.spec.scope == scope && ($0.phase != .ready || Self.cachedURL($0.spec) != nil) }
            .sorted { lhs, rhs in
                if lhs.phase == .downloading && rhs.phase != .downloading { return true }
                if rhs.phase == .downloading && lhs.phase != .downloading { return false }
                return lhs.spec.title.localizedStandardCompare(rhs.spec.title) == .orderedAscending
            }
    }

    nonisolated static func cachedRecords(scope: String) -> [FileDownloadRecord] {
        let root = cacheRoot.appendingPathComponent(scope, isDirectory: true)
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return dirs.compactMap { dir in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("download.json")),
                  let spec = try? JSONDecoder().decode(FileDownloadSpec.self, from: data),
                  spec.scope == scope, spec.key == dir.lastPathComponent,
                  let url = cachedURL(spec) else { return nil }
            let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int(spec.expectedBytes))
            return FileDownloadRecord(spec: spec, phase: .ready, received: size, total: size)
        }
    }

    func restoreCachedRecords(config: APIConfig) async {
        let scope = FileDownloadSpec.accountScope(config)
        let saved = await Task.detached(priority: .utility) { Self.cachedRecords(scope: scope) }.value
        for record in saved where records[record.id] == nil && Self.cachedURL(record.spec) != nil {
            records[record.id] = record
        }
    }

    nonisolated static func cacheBytes(scope: String) -> Int64 {
        let root = cacheRoot.appendingPathComponent(scope, isDirectory: true)
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let item as URL in items {
            if item.deletingLastPathComponent().lastPathComponent == "payload",
               let info = try? item.resourceValues(forKeys: Set(keys)), info.isRegularFile == true {
                total += Int64(info.fileSize ?? 0)
            }
        }
        return total
    }

    func clearCache(config: APIConfig) throws {
        let scope = FileDownloadSpec.accountScope(config)
        let root = Self.cacheRoot.appendingPathComponent(scope, isDirectory: true)
        let active = Set(tasks.keys)
        if FileManager.default.fileExists(atPath: root.path) {
            for dir in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                guard !active.contains(scope + "/" + dir.lastPathComponent) else { continue }
                try FileManager.default.removeItem(at: dir)
            }
        }
        records = records.filter { $0.value.spec.scope != scope || $0.value.phase != .ready }
        // Clear any old decoded images; their file URLs may no longer exist.
        ImageMemoryCache.shared.clear()
        InlineWebHeightCache.shared.clear()
    }
}

/// Main-queue delegate keeps UI state and file finalization ordered. Do not
/// dispatch the temporary download location asynchronously.
private final class FileTransferDelegate: NSObject, URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        MainActor.assumeIsolated {
            FileDownloadManager.shared.progress(downloadTask, received: totalBytesWritten, expected: totalBytesExpectedToWrite)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        MainActor.assumeIsolated { FileDownloadManager.shared.finish(downloadTask, location: location) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated { FileDownloadManager.shared.complete(task, error: error) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated { FileDownloadManager.shared.finishBackgroundEvents() }
    }
}

@MainActor
final class XuyuDownloadAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == FileDownloadManager.sessionIdentifier else { completionHandler(); return }
        FileDownloadManager.shared.reconnect(completion: completionHandler)
    }
}

/// Lightweight progress row used by cards, thumbnails, preview sheets and settings.
struct DownloadProgressLine: View {
    let record: FileDownloadRecord
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let fraction = record.fraction {
                ProgressView(value: fraction).tint(Theme.accent)
            } else {
                ProgressView().controlSize(.small).tint(Theme.accent)
            }
            HStack(spacing: 4) {
                Text(ByteCountFormatter.string(fromByteCount: record.received, countStyle: .file))
                if record.total > 0 {
                    Text("/ " + ByteCountFormatter.string(fromByteCount: record.total, countStyle: .file))
                }
                Spacer(minLength: 2)
                if let fraction = record.fraction { Text("\(Int(fraction * 100))%") }
            }
            .font(.system(size: compact ? 10 : 12))
            .foregroundStyle(Theme.secondaryInk)
            .monospacedDigit()
            .lineLimit(1)
        }
        .accessibilityLabel("文件下载进度")
    }
}

/// An account-scoped status displayed independently of the originating view.
struct DownloadCardStatus: View {
    let spec: FileDownloadSpec
    @State private var manager = FileDownloadManager.shared

    var body: some View {
        if let record = manager.status(spec) {
            switch record.phase {
            case .downloading:
                DownloadProgressLine(record: record, compact: true)
                    .frame(maxWidth: 155)
            case .ready:
                Label("已缓存", systemImage: "checkmark.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryInk)
            case .failed:
                Label("下载失败，点按重试", systemImage: "exclamationmark.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.destructive)
            }
        }
    }
}
