import Foundation

enum FolderRefresh {
    static func events(in directory: URL) -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { stream in
            let fd = open(directory.path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { stream.finish(); return }
            let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .attrib, .revoke], queue: .global(qos: .utility))
            watcher.setEventHandler { stream.yield(()) }
            watcher.setCancelHandler { close(fd) }
            stream.onTermination = { _ in watcher.cancel() }
            watcher.resume()
        }
    }

    final class Snapshot {
        let entries: [FileEntry]
        init(_ entries: [FileEntry]) { self.entries = entries }
    }
    static let cache: NSCache<NSString, Snapshot> = {
        let cache = NSCache<NSString, Snapshot>()
        cache.totalCostLimit = 20000
        cache.countLimit = 24
        return cache
    }()
}
