import Darwin
import Foundation
import UniformTypeIdentifiers

struct FileEntry: Identifiable, Sendable {
    var id: URL { url }
    let url: URL
    let name: String
    let isFolder: Bool
    let type: UTType?
    let bytes: Int?
    let kind: String
    let modified: Date?
    let created: Date?
}

struct FileSort: SortComparator, Codable {
    enum Field: String, Codable, CaseIterable {
        case name = "名称", size = "大小", kind = "种类", modified = "修改日期", created = "创建日期"
    }
    var field: Field = .name
    var order: SortOrder = .forward

    func compare(_ lhs: FileEntry, _ rhs: FileEntry) -> ComparisonResult {
        if lhs.isFolder != rhs.isFolder { return lhs.isFolder ? .orderedAscending : .orderedDescending }
        let (a, b) = order == .forward ? (lhs, rhs) : (rhs, lhs)
        func compareValues<T: Comparable>(_ first: T?, _ second: T?) -> ComparisonResult {
            switch (first, second) {
            case let (x?, y?): return x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending)
            case (nil, nil): return .orderedSame
            case (nil, _): return order == .forward ? .orderedDescending : .orderedAscending
            case (_, nil): return order == .forward ? .orderedAscending : .orderedDescending
            }
        }
        let result: ComparisonResult
        switch field {
        case .name: result = a.name.localizedStandardCompare(b.name)
        case .kind: result = a.kind.localizedStandardCompare(b.kind)
        case .size: result = compareValues(a.bytes, b.bytes)
        case .modified: result = compareValues(a.modified, b.modified)
        case .created: result = compareValues(a.created, b.created)
        }
        if result != .orderedSame { return result }
        let byName = lhs.name.localizedStandardCompare(rhs.name)
        return byName == .orderedSame ? lhs.url.path.compare(rhs.url.path) : byName
    }
}

enum FileAction: Sendable {
    case copy(URL, duplicateInPlace: Bool = false)
    case move(URL)
    case trash
    case deletePermanently(volumeID: Data)

    var isMove: Bool {
        if case .move = self { return true }
        return false
    }
}

// copyfile invokes its callbacks synchronously on the transfer worker.
final class TransferControl: @unchecked Sendable {
    enum State { case running, pausing, paused, cancelled }
    private let condition = NSCondition()
    private var current: State = .running

    var state: State {
        condition.lock()
        defer { condition.unlock() }
        return current
    }

    func togglePause() {
        condition.lock()
        defer { condition.unlock() }
        guard current != .cancelled else { return }
        current = current == .running ? .pausing : .running
        condition.broadcast()
    }

    func cancel() {
        condition.lock()
        current = .cancelled
        condition.broadcast()
        condition.unlock()
    }

    func checkpoint() throws {
        condition.lock()
        defer { condition.unlock() }
        while current == .pausing || current == .paused {
            current = .paused
            condition.wait()
        }
        if current == .cancelled { throw CancellationError() }
    }
}

private final class CopyMonitor {
    let progress: Progress
    let control: TransferControl
    init(_ progress: Progress, _ control: TransferControl) {
        self.progress = progress
        self.control = control
    }
}

enum DirectoryBrowser {
    struct SearchMatch: Identifiable, Sendable {
        var id: URL { url }
        let url: URL
        let name: String
        let isFolder: Bool
    }

    struct SearchSummary: Sendable {
        var skipped = 0
        var truncated = false
    }

    static let searchLimit = 2_000

    static func search(in root: URL, matching text: String, showsHidden: Bool, limit: Int = searchLimit,
                       receive: @MainActor @Sendable ([SearchMatch]) -> Void) async throws -> SearchSummary {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return SearchSummary() }
        try Task.checkCancellation()
        guard try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                || root.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: root])
        }
        let keys: Set<URLResourceKey> = [.localizedNameKey, .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !showsHidden { options.insert(.skipsHiddenFiles) }

        var rootError: Error?
        var summary = SearchSummary()
        guard let urls = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                                       options: options, errorHandler: { url, error in
            if url.path == root.path {
                rootError = error
                return false
            }
            summary.skipped += 1
            return !Task.isCancelled
        }) else { throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: root]) }

        var batch: [SearchMatch] = []
        var count = 0
        let clock = ContinuousClock()
        var publishAt = clock.now
        while true {
            try Task.checkCancellation()
            guard let url = urls.nextObject() as? URL else { break }
            let values = try? url.resourceValues(forKeys: keys)
            let name = values?.localizedName ?? url.lastPathComponent
            if name.localizedStandardContains(query) || url.lastPathComponent.localizedStandardContains(query) {
                guard count < limit else {
                    summary.truncated = true
                    break
                }
                let isFolder = values?.isDirectory == true && values?.isPackage != true
                    && values?.isSymbolicLink != true
                batch.append(SearchMatch(url: url, name: name, isFolder: isFolder))
                count += 1
            }
            if !batch.isEmpty, batch.count >= 64 || clock.now >= publishAt {
                await receive(batch)
                batch.removeAll(keepingCapacity: true)
                publishAt = clock.now + .milliseconds(100)
            }
        }
        try Task.checkCancellation()
        if let rootError { throw rootError }
        if !batch.isEmpty { await receive(batch) }
        return summary
    }

    static func list(_ url: URL, showsHidden: Bool, sort: FileSort = FileSort()) throws -> [FileEntry] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .localizedNameKey,
                                         .contentTypeKey, .fileSizeKey, .localizedTypeDescriptionKey, .contentModificationDateKey, .creationDateKey]
        let children = try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: Array(keys), options: showsHidden ? [] : [.skipsHiddenFiles]
        )
        return try children.map { child in
            try Task.checkCancellation()
            let values = try? child.resourceValues(forKeys: keys)
            let target = values?.isSymbolicLink == true
                ? try? child.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                : values
            let folder = target?.isDirectory == true && target?.isPackage != true
            return FileEntry(url: child, name: values?.localizedName ?? child.lastPathComponent,
                             isFolder: folder, type: values?.contentType, bytes: folder ? nil : values?.fileSize,
                             kind: values?.localizedTypeDescription ?? values?.contentType?.localizedDescription ?? (folder ? "文件夹" : "文件"),
                             modified: values?.contentModificationDate, created: values?.creationDate)
        }.sorted(using: sort)
    }

    enum ConflictAction { case keepBoth, replace, skip, stop }
    enum ConflictChoice {
        case keepBoth, replace, skip, stop
        case applyToAll(ConflictAction)

        var action: ConflictAction {
            switch self {
            case .keepBoth: return .keepBoth
            case .replace: return .replace
            case .skip: return .skip
            case .stop: return .stop
            case .applyToAll(let action): return action
            }
        }
    }

    struct Conflict: Identifiable, Sendable {
        let id = UUID()
        let source: URL
        let target: URL
        let hasFollowingItems: Bool
        let canReplace: Bool
    }

    struct TransferResult {
        var errors: [String] = []
        var remaining: [URL] = []
    }

    // lstat identifies the directory entry itself, including a dangling symbolic link.
    private struct Entry: Equatable {
        let device: dev_t
        let bytes: Int64
        let inode: ino_t
        let mode: mode_t
        let seconds: Int
        let nanoseconds: Int
        var regular: Bool { mode & S_IFMT == S_IFREG }

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            bytes = info.st_size
            (device, inode, mode) = (info.st_dev, info.st_ino, info.st_mode)
            (seconds, nanoseconds) = (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        }
    }

    static func perform(_ action: FileAction, on sources: [URL], control: TransferControl = TransferControl(),
                        onTransfer: @MainActor @Sendable (URL, Int, Progress) -> Void = { _, _, _ in },
                        decide: @Sendable (Conflict) async -> ConflictChoice) async -> TransferResult {
        var result = TransferResult()
        var repeated: ConflictAction?
        for (index, source) in sources.enumerated() {
            do {
                let folder: URL
                let duplicate: Bool
                switch action {
                case .deletePermanently(let volumeID):
                    let parent = source.deletingLastPathComponent()
                    var volume = statfs()
                    guard statfs(parent.path, &volume) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    guard withUnsafeBytes(of: volume.f_fsid, { Data($0) }) == volumeID,
                          let entry = Entry(source), let container = Entry(parent.resolvingSymlinksInPath()),
                          entry.device == container.device, entry != container else { throw Failure.changed }
                    try FileManager.default.removeItem(at: source)
                    continue
                case .trash:
                    try FileManager.default.trashItem(at: source, resultingItemURL: nil)
                    continue
                case .copy(let url, let duplicateInPlace):
                    folder = url
                    duplicate = duplicateInPlace && source.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == url.resolvingSymlinksInPath().standardizedFileURL.path
                case .move(let url):
                    folder = url
                    duplicate = false
                }
                if control.state == .cancelled { throw CancellationError() }
                let target = try destination(for: source, in: folder)
                let progress = Progress(totalUnitCount: -1)
                await onTransfer(source, index + 1, progress)
                @Sendable func transfer(to url: URL) throws {
                    try transferItem(source, to: url, moving: action.isMove, progress: progress, control: control)
                }
                var keepBoth = duplicate
                var replacing: Entry?
                if !duplicate, let existing = Entry(target) {
                    guard let original = Entry(source) else { throw CocoaError(.fileNoSuchFile) }
                    let conflict = Conflict(source: source, target: target, hasFollowingItems: index + 1 < sources.count,
                                            canReplace: original.regular && existing.regular && original != existing)
                    let resolution: ConflictAction
                    if let repeated, repeated != .replace || conflict.canReplace {
                        resolution = repeated
                    } else {
                        let choice = await decide(conflict)
                        resolution = choice.action
                        if case .applyToAll = choice { repeated = resolution }
                    }
                    switch resolution {
                    case .skip:
                        result.remaining.append(source)
                        continue
                    case .stop:
                        result.remaining.append(contentsOf: sources[index...])
                        return result
                    case .keepBoth: keepBoth = true
                    case .replace:
                        guard conflict.canReplace, Entry(source) == original else { throw Failure.changed }
                        replacing = existing
                    }
                }
                let warning: String? = try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async { [keepBoth, replacing] in
                        continuation.resume(with: Result {
                            try control.checkpoint()
                            if let replacing { return try replace(target, expected: replacing, transfer: transfer) }
                            try transfer(to: keepBoth ? availableCopy(of: target) : target)
                            return nil
                        })
                    }
                }
                if let warning { result.errors.append(warning) }
            } catch is CancellationError {
                result.remaining.append(contentsOf: sources[index...])
                return result
            } catch {
                result.remaining.append(source)
                result.errors.append("\(source.lastPathComponent) · \(error.localizedDescription)")
            }
        }
        return result
    }

    private static func transferItem(_ source: URL, to target: URL, moving: Bool, progress: Progress, control: TransferControl) throws {
        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        var destinationInfo = stat()
        guard let original = Entry(source), original.regular,
              !moving || (stat(parent.path, &destinationInfo) == 0 && destinationInfo.st_dev != original.device) else {
            if moving { try fm.moveItem(at: source, to: target) }
            else { try fm.copyItem(at: source, to: target) }
            return
        }

        // Publish the destination only after all file data and metadata have been copied.
        let staging = parent.appendingPathComponent(".panedesk-transfer-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent("data")
        guard let state = copyfile_state_alloc() else { throw POSIXError(.ENOMEM) }
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { what, stage, state, _, _, context in
            guard let context else { return COPYFILE_QUIT }
            let monitor = Unmanaged<CopyMonitor>.fromOpaque(context).takeUnretainedValue()
            do { try monitor.control.checkpoint() } catch { return COPYFILE_QUIT }
            if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS {
                var copied: off_t = 0
                if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 {
                    monitor.progress.completedUnitCount = copied
                }
            }
            return COPYFILE_CONTINUE
        }
        let monitor = CopyMonitor(progress, control)
        defer { withExtendedLifetime(monitor) {} }
        let context = Unmanaged.passUnretained(monitor).toOpaque()
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self)) == 0,
              copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), context) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        progress.totalUnitCount = original.bytes
        var flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
        if !moving { flags |= copyfile_flags_t(COPYFILE_CLONE) }
        guard copyfile(source.path, temporary.path, state, flags) == 0 else {
            let code = errno
            if control.state == .cancelled { throw CancellationError() }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        try control.checkpoint()
        guard Entry(source) == original else { throw Failure.changed }
        try fm.moveItem(at: temporary, to: target)
        if moving {
            guard Entry(source) == original else { throw Failure.changed }
            guard unlink(source.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }
        progress.completedUnitCount = original.bytes
    }

    private static func availableCopy(of target: URL) -> URL {
        let stem = target.deletingPathExtension().lastPathComponent
        let ext = target.pathExtension
        var number = 1
        while true {
            let suffix = number == 1 ? " 副本" : " 副本 " + String(number)
            let candidate = target.deletingLastPathComponent().appendingPathComponent(stem + suffix + (ext.isEmpty ? "" : "." + ext))
            if Entry(candidate) == nil { return candidate }
            number += 1
        }
    }

    private static func replace(_ target: URL, expected: Entry, transfer: (URL) throws -> Void) throws -> String? {
        let backup = target.deletingLastPathComponent().appendingPathComponent(".panedesk-backup-" + UUID().uuidString)
        // Keep the original on the same volume until the incoming transfer succeeds.
        let fm = FileManager.default
        guard Entry(target) == expected else { throw Failure.changed }
        try fm.moveItem(at: target, to: backup)
        do {
            guard Entry(backup) == expected else { throw Failure.changed }
            try transfer(target)
        } catch {
            do { try fm.moveItem(at: backup, to: target) }
            catch { throw Failure.backup(backup.path) }
            throw error
        }
        return unlink(backup.path) == 0 ? nil : Failure.backup(backup.path).localizedDescription
    }

    static func validateName(_ name: String) throws {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.contains("/")
            || name.contains("\0") || name == "." || name == ".." {
            throw Failure.invalidName
        }
    }

    private static func destination(for source: URL, in folder: URL) throws -> URL {
        let sourcePath = source.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let folderPath = folder.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        if folderPath.starts(with: sourcePath) { throw Failure.recursiveTransfer }
        return folder.appendingPathComponent(source.lastPathComponent)
    }

    private enum Failure: LocalizedError {
        case invalidName, recursiveTransfer, changed
        case backup(String)

        var errorDescription: String? {
            switch self {
            case .changed: "项目已发生变化，请刷新后再试。"
            case .backup(let path): "原目标文件保存在：\(path)。请核对目标目录。"
            case .invalidName: "请输入有效的文件名。"
            case .recursiveTransfer: "无法将文件夹传到自身或其子目录。"
            }
        }
    }
}
