import Foundation
import NetFS

struct ServerAddress: Sendable {
    let url: URL

    init(_ address: String) throws {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(),
              let host = parts.host, !host.isEmpty, host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              parts.port.map({ (1...65535).contains($0) }) != false else {
            throw ConnectionError.invalidAddress
        }
        guard parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else {
            throw ConnectionError.addressHasCredentialsOrParameters
        }
        switch scheme {
        case "smb", "http", "https": parts.scheme = scheme
        case "webdav": parts.scheme = "http"
        case "webdavs": parts.scheme = "https"
        default: throw ConnectionError.invalidAddress
        }
        parts.host = host.lowercased()
        guard let url = parts.url else { throw ConnectionError.invalidAddress }
        self.url = url
    }

    var title: String {
        let path = url.lastPathComponent
        return path.isEmpty || path == "/" ? url.host ?? url.absoluteString : path
    }
}

struct NetworkVolume: Identifiable, Sendable {
    var id: URL { url }
    let url: URL
    let name: String
    let endpoint: NetworkEndpoint?
    var server: ServerAddress? = nil
    var mountID: Data? = nil
}

struct MountedDisk: Identifiable, Sendable {
    var id: URL { url }
    let url: URL
    let name: String
}

struct NetworkEndpoint: Hashable, Sendable {
    private let scheme: String
    private let host: String
    private let port: Int
    private let path: [String]

    init?(_ url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), let host = parts.host, !host.isEmpty else { return nil }
        let defaultPort: Int
        switch scheme {
        case "smb": defaultPort = 445
        case "http": defaultPort = 80
        case "https": defaultPort = 443
        default: return nil
        }
        self.scheme = scheme
        self.host = host.lowercased()
        self.port = parts.port ?? defaultPort
        let path = parts.percentEncodedPath
        let normalized = path.hasSuffix("/") ? path.dropLast() : path[...]
        self.path = normalized.split(separator: "/", omittingEmptySubsequences: false).map {
            $0.removingPercentEncoding ?? String($0)
        }
    }
}

enum NetworkShare {
    static func mountedVolumes() -> [NetworkVolume] { mountedLocations().network }

    static func mountedLocations() -> (disks: [MountedDisk], network: [NetworkVolume]) {
        // Use cached mount metadata so listing an unavailable share requires no network requests.
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&table, MNT_NOWAIT)
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        let name = (try? root.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName) ?? "Macintosh HD"
        let startup = MountedDisk(url: root, name: name)
        guard count > 0, let table else { return ([startup], []) }
        defer { free(table) }
        var disks: [MountedDisk] = []
        var network: [NetworkVolume] = []
        for entry in UnsafeBufferPointer(start: table, count: Int(count)) {
            guard entry.f_flags & UInt32(MNT_DONTBROWSE) == 0 else { continue }
            let type = mountString(entry.f_fstypename)
            guard type != "autofs" else { continue }
            let path = mountString(entry.f_mntonname)
            let url = URL(fileURLWithPath: path, isDirectory: true)
            if entry.f_flags & UInt32(MNT_LOCAL) != 0 {
                if url.deletingLastPathComponent().path == "/Volumes", !url.lastPathComponent.hasPrefix(".") {
                    disks.append(MountedDisk(url: url, name: url.lastPathComponent))
                }
                continue
            }
            let source = mountString(entry.f_mntfromname)
            let address = type == "smbfs" && source.hasPrefix("//") ? "smb:" + source : source
            let server = mountAddress(address)
            network.append(NetworkVolume(url: url, name: url.lastPathComponent,
                                         endpoint: server.flatMap { NetworkEndpoint($0.url) }, server: server,
                                         mountID: withUnsafeBytes(of: entry.f_fsid) { Data($0) }))
        }
        disks.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        network.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return ([startup] + disks, network)
    }

    static func mountAddress(_ source: String) -> ServerAddress? {
        guard var parts = URLComponents(string: source) else { return nil }
        parts.user = nil
        parts.password = nil
        guard let address = parts.string else { return nil }
        return try? ServerAddress(address)
    }

    private static func mountString<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
    }

    static func mountedDirectory(for server: ServerAddress) -> URL? {
        guard let endpoint = NetworkEndpoint(server.url) else { return nil }
        return mountedVolumes().first { $0.endpoint == endpoint }?.url
    }

    static func directoryReadError(at url: URL) -> Int32? {
        guard let dir = opendir(url.path) else { return errno }
        defer { closedir(dir) }
        errno = 0
        return readdir(dir) == nil && errno != 0 ? errno : nil
    }

    static func unmountedServers(_ servers: [SavedServer], volumes: [NetworkVolume]) -> [SavedServer] {
        let mounted = Set(volumes.compactMap(\.endpoint))
        return servers.filter { server in
            guard let endpoint = NetworkEndpoint(server.address) else { return true }
            return !mounted.contains(endpoint)
        }
    }

    static func reconnectTarget(for directory: URL, volumes: [NetworkVolume], disks: [MountedDisk],
                                servers: [SavedServer]) -> SavedServer? {
        let path = directory.pathComponents
        if let volume = volumes.first(where: { path.starts(with: $0.url.pathComponents) }) {
            if let endpoint = volume.endpoint,
               var saved = servers.first(where: { NetworkEndpoint($0.address) == endpoint }) {
                saved.mountDirectory = volume.url
                return saved
            }
            return volume.server.map { SavedServer(address: $0.url, asGuest: false, mountDirectory: volume.url) }
        }
        if disks.contains(where: { $0.url.path != "/" && path.starts(with: $0.url.pathComponents) }) { return nil }
        let matches = servers.filter { server in
            server.mountDirectory.map { path.starts(with: $0.pathComponents) } == true
        }
        return matches.count == 1 ? matches[0] : nil
    }
}

protocol NetworkMountDriver: Sendable {
    func start(_ server: ServerAddress, asGuest: Bool, completion: @escaping @Sendable (Int32, [String]) -> Void)
    func cancel()
}

private final class NetFSMountDriver: NetworkMountDriver, @unchecked Sendable {
    // All accesses to the NetFS token, including completion and cancellation, use this queue.
    private let queue = DispatchQueue(label: "PaneDesk.NetFSMount")
    private var id: AsyncRequestID?
    private let interactive: Bool

    init(interactive: Bool) { self.interactive = interactive }

    func start(_ server: ServerAddress, asGuest: Bool, completion: @escaping @Sendable (Int32, [String]) -> Void) {
        queue.async { [self] in
            var token: AsyncRequestID?
            let status = NetFSMountURLAsync(server.url as CFURL, nil, nil, nil,
                                            openOptions(server, asGuest: asGuest), nil, &token, queue) {
                [self] status, _, paths in
                id = nil
                completion(status, paths as? [String] ?? [])
            }
            if status == 0 { id = token } else { completion(status, []) }
        }
    }

    func cancel() {
        queue.async { [self] in
            guard let token = id else { return }
            id = nil
            _ = NetFSMountURLCancel(token)
        }
    }

    private func openOptions(_ server: ServerAddress, asGuest: Bool) -> NSMutableDictionary {
        let options = NSMutableDictionary()
        if asGuest {
            // NetAuth still needs to present the share picker for SMB server-only addresses.
            options["Guest"] = true
            if server.url.scheme != "smb" || !server.url.path.split(separator: "/").isEmpty {
                options["UIOption"] = "NoUI"
            }
        }
        if let host = server.url.host, ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host) {
            options["AllowLoopback"] = true
        }
        if !interactive { options["UIOption"] = "NoUI" }
        return options
    }
}

@MainActor
final class NetworkMountRequest {
    private let driver: any NetworkMountDriver
    private let timeout: Duration
    private var continuation: CheckedContinuation<[URL], Error>?
    private var deadline: Task<Void, Never>?
    private var ejectProcess: Process?

    convenience init(interactive: Bool = true) {
        self.init(driver: NetFSMountDriver(interactive: interactive))
    }

    init(driver: any NetworkMountDriver, timeout: Duration = .seconds(60)) {
        self.driver = driver
        self.timeout = timeout
    }

    func mount(_ server: ServerAddress, asGuest: Bool, replacing volume: NetworkVolume? = nil) async throws -> [URL] {
        try await withCheckedThrowingContinuation { waiting in
            continuation = waiting
            deadline = Task {
                do { try await Task.sleep(for: timeout) } catch { return }
                stop(with: ConnectionError.timedOut)
            }
            if let volume {
                Task { await eject(volume, thenMount: server, asGuest: asGuest) }
            } else {
                startMount(server, asGuest: asGuest)
            }
        }
    }

    private func eject(_ volume: NetworkVolume, thenMount server: ServerAddress, asGuest: Bool) async {
        let current = await Task.detached { NetworkShare.mountedLocations() }.value
        guard continuation != nil else { return }
        if current.disks.contains(where: { $0.url.path == volume.url.path }) {
            complete(.failure(ConnectionError.changedMount))
            return
        }
        guard let live = current.network.first(where: { $0.url.path == volume.url.path }) else {
            startMount(server, asGuest: asGuest)
            return
        }
        guard live.mountID == volume.mountID, let endpoint = live.endpoint,
              endpoint == volume.endpoint, endpoint == NetworkEndpoint(server.url) else {
            complete(.failure(ConnectionError.changedMount))
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/umount")
        process.arguments = [volume.url.path]
        let errors = Pipe()
        process.standardError = errors
        process.terminationHandler = { [weak self] process in
            let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            Task { @MainActor in
                guard let self, self.continuation != nil else { return }
                self.ejectProcess = nil
                if process.terminationStatus == 0 {
                    self.startMount(server, asGuest: asGuest)
                } else {
                    self.complete(.failure(ConnectionError.ejectFailed(message)))
                }
            }
        }
        ejectProcess = process
        do { try process.run() } catch { complete(.failure(error)) }
    }

    private func startMount(_ server: ServerAddress, asGuest: Bool) {
        driver.start(server, asGuest: asGuest) { [weak self] status, paths in
            Task { @MainActor in
                guard let self, self.continuation != nil else { return }
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try Self.readableMounts(status: status, paths: paths, server: server, asGuest: asGuest) }
                }.value
                self.complete(result)
            }
        }
    }

    private nonisolated static func readableMounts(status: Int32, paths: [String], server: ServerAddress,
                                                   asGuest: Bool) throws -> [URL] {
        if status == -128 || status == ECANCELED { throw CancellationError() }
        guard status == 0 || status == EEXIST else { throw ConnectionError.mountFailed(status) }
        var urls = paths.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0, isDirectory: true) }
        if urls.isEmpty, !asGuest, let existing = NetworkShare.mountedDirectory(for: server) {
            urls = [existing]
        }
        guard let first = urls.first else { throw ConnectionError.missingMountPoint }
        // A stale mount can still appear in the kernel table. Check the directory the pane will open.
        if let error = NetworkShare.directoryReadError(at: first) { throw ConnectionError.unreadableMount(error) }
        return urls
    }

    func cancel() { stop(with: CancellationError()) }

    private func stop(with error: Error) {
        guard continuation != nil else { return }
        if let process = ejectProcess, process.isRunning { process.terminate() }
        complete(.failure(error))
        driver.cancel()
    }

    private func complete(_ result: Result<[URL], Error>) {
        guard let waiting = continuation else { return }
        continuation = nil
        deadline?.cancel()
        deadline = nil
        waiting.resume(with: result)
    }
}

enum ConnectionError: LocalizedError {
    case invalidAddress, addressHasCredentialsOrParameters, mountFailed(Int32), missingMountPoint, unreadableMount(Int32), timedOut
    case changedMount, ejectFailed(String)

    var needsLogin: Bool {
        guard case .mountFailed(let status) = self else { return false }
        return [EACCES, EPERM, EAUTH, -5045, -5046, -5999, -5023, -6004].contains(status)
    }

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "请输入有效的 SMB 或 WebDAV 服务器地址。"
        case .addressHasCredentialsOrParameters:
            return "请从地址中移除账号、密码和链接参数，在 macOS 登录窗口中输入凭据。"
        case .mountFailed(let status):
            if status == -5998 || status == -6003 { return "服务器没有当前账号可访问的共享目录。" }
            let domain = status > 0 ? NSPOSIXErrorDomain : NSOSStatusErrorDomain
            let cause = NSError(domain: domain, code: Int(status)).localizedDescription
            return "无法挂载服务器。\(cause)（\(status)）"
        case .changedMount:
            return "该位置的挂载卷已变化，请刷新侧栏后重试。"
        case .ejectFailed(let message):
            return "无法推出共享卷，请关闭正在使用该卷的文件后重试。\n\(message)"
        case .timedOut:
            return "等待服务器响应超时。请确认网络可用后重新连接。"
        case .unreadableMount(let code):
            let cause = NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription
            return "系统返回的挂载目录无法读取。\(cause)（\(code)）。如果访达中仍有失效的共享卷，可先推出该卷再重连。"
        case .missingMountPoint:
            return "服务器未返回可打开的挂载目录。"
        }
    }
}
