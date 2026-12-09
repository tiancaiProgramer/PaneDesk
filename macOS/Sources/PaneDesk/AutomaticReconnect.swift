import Foundation

@MainActor
final class AutomaticReconnect {
    static let shared = AutomaticReconnect()
    static let preference = "automaticallyReconnectNetworkFolders"

    enum Status {
        case available(URL)
        case message(String)
    }

    enum Health {
        case available(URL), disconnected(NetworkVolume?), inaccessible
    }

    @MainActor private final class Watch {
        let server: SavedServer
        var listeners: [UUID: AsyncStream<Status>.Continuation] = [:]
        var worker: Task<Void, Never>?
        var request: NetworkMountRequest?
        var status: Status?
        var paused = false

        init(_ server: SavedServer) { self.server = server }

        func publish(_ value: Status) {
            status = value
            for listener in listeners.values { listener.yield(value) }
        }

        func stop() {
            worker?.cancel()
            worker = nil
            request?.cancel()
            request = nil
            status = nil
        }
    }

    private var watches: [NetworkEndpoint: Watch] = [:]
    private var manual: Set<NetworkEndpoint> = []
    private let probe: @Sendable (SavedServer) async -> Health
    private let makeRequest: @MainActor () -> NetworkMountRequest
    private let checkInterval: Duration
    private let firstRetry: Duration

    init(checkInterval: Duration = .seconds(15), firstRetry: Duration = .seconds(5),
         probe: @escaping @Sendable (SavedServer) async -> Health = { saved in
             await Task.detached(priority: .utility) { AutomaticReconnect.health(of: saved) }.value
         }, makeRequest: @escaping @MainActor () -> NetworkMountRequest = { NetworkMountRequest(interactive: false) }) {
        self.checkInterval = checkInterval
        self.firstRetry = firstRetry
        self.probe = probe
        self.makeRequest = makeRequest
    }

    func observe(_ saved: SavedServer) -> AsyncStream<Status> {
        let (stream, listener) = AsyncStream<Status>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // An SMB host alone opens a share picker and does not identify a volume to restore.
        if saved.address.scheme == "smb", saved.address.pathComponents.filter({ $0 != "/" }).isEmpty {
            listener.finish()
            return stream
        }
        guard let endpoint = NetworkEndpoint(saved.address) else { listener.finish(); return stream }
        let watch = watches[endpoint] ?? Watch(saved)
        watches[endpoint] = watch
        let id = UUID()
        watch.listeners[id] = listener
        if let status = watch.status { listener.yield(status) }
        listener.onTermination = { [weak self] _ in
            Task { @MainActor in self?.removeListener(id, from: endpoint) }
        }
        start(watch, for: endpoint)
        return stream
    }

    private func removeListener(_ id: UUID, from endpoint: NetworkEndpoint) {
        guard let watch = watches[endpoint] else { return }
        watch.listeners[id] = nil
        if watch.listeners.isEmpty {
            watch.stop()
            watches[endpoint] = nil
        }
    }

    func beginManual(_ endpoint: NetworkEndpoint) -> Bool {
        guard manual.insert(endpoint).inserted else { return false }
        watches[endpoint]?.stop()
        watches[endpoint]?.publish(.message("正在手动连接…"))
        return true
    }

    func endManual(_ endpoint: NetworkEndpoint, cancelled: Bool = false) {
        manual.remove(endpoint)
        guard let watch = watches[endpoint] else { return }
        watch.paused = cancelled
        if cancelled { watch.publish(.message("已取消连接，可重新打开目录或手动连接")) }
        else { start(watch, for: endpoint) }
    }

    private func start(_ watch: Watch, for endpoint: NetworkEndpoint) {
        guard watch.worker == nil, !watch.paused, !manual.contains(endpoint),
              let server = try? ServerAddress(watch.server.address.absoluteString) else { return }
        watch.worker = Task {
            var delay = firstRetry
            var previousRoot: URL?
            var needsLogin = false
            while !Task.isCancelled {
                let state = await probe(watch.server)
                guard !Task.isCancelled else { return }
                var next = checkInterval
                switch state {
                case .available(let root):
                    needsLogin = false
                    if root != previousRoot { watch.publish(.available(root)) }
                    previousRoot = root
                    delay = firstRetry
                case .inaccessible:
                    previousRoot = nil
                    watch.publish(.message("共享目录不可读取，请检查访问权限或挂载位置"))
                case .disconnected where needsLogin:
                    break
                case .disconnected(let stale):
                    let request = makeRequest()
                    watch.request = request
                    watch.publish(.message("正在自动重连…"))
                    do {
                        let roots = try await request.mount(server, asGuest: watch.server.asGuest, replacing: stale)
                        guard !Task.isCancelled, let root = roots.first else { return }
                        previousRoot = root
                        watch.publish(.available(root))
                        delay = firstRetry
                    } catch {
                        guard !Task.isCancelled else { return }
                        previousRoot = nil
                        needsLogin = (error as? ConnectionError)?.needsLogin == true
                        if needsLogin {
                            watch.publish(.message("服务器要求重新登录，请按 ⌘K 更新登录信息"))
                        } else {
                            next = delay
                            watch.publish(.message("将在 " + String(max(1, delay.components.seconds)) + " 秒后重试。" + error.localizedDescription))
                            delay = min(delay * 2, .seconds(60))
                        }
                    }
                    watch.request = nil
                }
                do { try await Task.sleep(for: next) } catch { return }
            }
        }
    }

    nonisolated static func health(of saved: SavedServer) -> Health {
        guard let endpoint = NetworkEndpoint(saved.address) else { return .inaccessible }
        let locations = NetworkShare.mountedLocations()
        let candidates = locations.network.filter { $0.endpoint == endpoint }
        guard let live = candidates.first(where: { $0.url.path == saved.mountDirectory?.path }) ?? candidates.first else {
            if let path = saved.mountDirectory?.path,
               locations.disks.contains(where: { $0.url.path == path }) || locations.network.contains(where: { $0.url.path == path }) {
                return .inaccessible
            }
            return .disconnected(nil)
        }
        guard let error = NetworkShare.directoryReadError(at: live.url) else { return .available(live.url) }
        switch error {
        case ETIMEDOUT, ESTALE, ENOTCONN, ECONNRESET, ECONNREFUSED, EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENETUNREACH, ENXIO, EIO, ENOENT:
            return .disconnected(live)
        default:
            return .inaccessible
        }
    }
}
