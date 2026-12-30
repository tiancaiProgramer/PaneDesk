import Combine
import Foundation

@MainActor
final class WorkspaceController: ObservableObject {
    @Published private(set) var session: Session
    @Published private(set) var revision = 0
    struct TransferStatus {
        let control: TransferControl
        let moving: Bool
        let file: URL
        let index: Int
        let count: Int
        let progress: Progress
    }
    @Published private(set) var transferStatus: TransferStatus?
    @Published private(set) var isWorking = false
    @Published private(set) var isConnecting = false
    @Published private(set) var networkVolumes: [NetworkVolume] = []
    @Published private(set) var disks: [MountedDisk] = []
    @Published var operationError: String?
    @Published var storeError: String?
    @Published var showsServerConnection = false
    @Published var pendingRemount: Remount?
    @Published var reconnectFailure: ReconnectFailure?
    @Published var searchScope: SearchScope?
    static let filesChanged = Notification.Name("PaneDeskFilesChanged")
    var chooseConflict: ((DirectoryBrowser.Conflict) async -> DirectoryBrowser.ConflictChoice)?
    let newFolderRequested = PassthroughSubject<Int, Never>()
    let movePasteRequested = PassthroughSubject<Int, Never>()
    let copyRequested = PassthroughSubject<Int, Never>()
    @Published var zoomedPane: Int?
    private var closedTabs: [URL] = []
    let fileShortcut = PassthroughSubject<UInt16, Never>()

    func focusPane(_ index: Int) {
        guard index < workspace.layout.count else { return }
        if zoomedPane != nil { zoomedPane = index }
        selectPane(index)
        listFocusRequested.send(index)
    }

    func toggleZoom(_ index: Int) {
        guard workspace.layout.count > 1 else { return }
        selectPane(index)
        zoomedPane = zoomedPane == nil ? index : nil
    }

    func reopenTab() {
        if let directory = closedTabs.popLast() { addTab(in: workspace.active, directory: directory) }
    }

    let listFocusRequested = PassthroughSubject<Int, Never>()

    private let store: WorkspaceStore
    private var canSave = true
    private var history: [UUID: History] = [:]
    private var volumeRefresh: Task<Void, Never>?
    private var mountRequest: NetworkMountRequest?
    private var knownShares: [URL: SavedServer] = [:]

    init(store: WorkspaceStore = .local()) {
        self.store = store
        do {
            session = try store.load()
        } catch {
            session = Session(current: Workspace(home: store.home))
            canSave = false
            storeError = "无法读取工作区。原记录已保留，本次使用默认目录。"
        }
    }

    var workspace: Workspace { session.current }

    struct SearchScope: Identifiable {
        let id = UUID()
        let pane: Int
        let directory: URL
        let showsHidden: Bool
    }

    func openSearch() {
        guard searchScope == nil, !showsServerConnection else { return }
        let pane = workspace.active
        searchScope = SearchScope(pane: pane, directory: workspace.panes[pane].tab.directory,
                                  showsHidden: workspace.showsHidden)
    }

    func selectPane(_ index: Int) {
        guard (0..<workspace.layout.count).contains(index), workspace.active != index else { return }
        update { $0.current.active = index }
    }

    func cyclePane(backwards: Bool = false) {
        let count = workspace.layout.count
        guard count > 1 else { return }
        let target = (workspace.active + (backwards ? count - 1 : 1)) % count
        focusPane(target)
    }

    func setSort(_ sort: FileSort, in pane: Int) {
        guard (workspace.panes[pane].sort ?? FileSort()) != sort else { return }
        update { $0.current.panes[pane].sort = sort }
    }

    func setLayout(_ layout: PaneLayout) {
        zoomedPane = nil
        update {
            $0.current.layout = layout
            $0.current.active = min($0.current.active, layout.count - 1)
        }
    }

    func navigate(to url: URL, in pane: Int) {
        let tab = workspace.panes[pane].tab
        let directory = url.standardizedFileURL
        guard directory.path != tab.directory.path else { selectPane(pane); return }
        history[tab.id, default: History()].back.append(tab.directory)
        history[tab.id]?.forward.removeAll()
        setDirectory(directory, for: tab.id, in: pane)
    }

    func canGo(_ backwards: Bool, in pane: Int) -> Bool {
        guard let paths = history[workspace.panes[pane].selected] else { return false }
        return !(backwards ? paths.back : paths.forward).isEmpty
    }

    func go(_ backwards: Bool, in pane: Int) {
        let tab = workspace.panes[pane].tab
        guard var paths = history[tab.id] else { return }
        let directory = backwards ? paths.back.popLast() : paths.forward.popLast()
        guard let directory else { return }
        if backwards { paths.forward.append(tab.directory) } else { paths.back.append(tab.directory) }
        history[tab.id] = paths
        setDirectory(directory, for: tab.id, in: pane)
    }

    private func setDirectory(_ directory: URL, for tab: UUID, in pane: Int) {
        update {
            if let index = $0.current.panes[pane].tabs.firstIndex(where: { $0.id == tab }) {
                $0.current.panes[pane].tabs[index].directory = directory
                $0.current.active = pane
            }
        }
    }

    func selectTab(_ tab: UUID, in pane: Int) {
        update {
            $0.current.panes[pane].selected = tab
            $0.current.active = pane
        }
    }

    func addTab(in pane: Int, directory: URL? = nil) {
        let tab = FolderTab(directory: directory ?? workspace.panes[pane].tab.directory)
        update {
            $0.current.panes[pane].tabs.append(tab)
            $0.current.panes[pane].selected = tab.id
            $0.current.active = pane
        }
    }

    func closeTab(_ id: UUID, in pane: Int) {
        let state = workspace.panes[pane]
        guard state.tabs.count > 1, let index = state.tabs.firstIndex(where: { $0.id == id }) else { return }
        closedTabs.append(state.tabs[index].directory)
        if closedTabs.count > 20 { closedTabs.removeFirst() }
        history.removeValue(forKey: id)
        update {
            $0.current.panes[pane].tabs.remove(at: index)
            if state.selected == id {
                $0.current.panes[pane].selected = state.tabs[index == 0 ? 1 : index - 1].id
            }
        }
    }

    func toggleHidden() { update { $0.current.showsHidden.toggle() } }
    func toggleSidebar() { update { $0.current.sidebarHidden.toggle() } }
    func refresh() { revision += 1 }

    func addBookmark(_ url: URL) {
        guard !session.bookmarks.contains(where: { $0.path == url.path }) else { return }
        update { $0.bookmarks.append(url) }
    }

    func removeBookmark(_ url: URL) { update { $0.bookmarks.removeAll { $0.path == url.path } } }

    enum ConnectionResult {
        case connected, cancelled, failed(String)
    }

    struct Remount {
        let volume: NetworkVolume
        let server: SavedServer
        let pane: Int
        let directory: URL
    }

    struct ReconnectFailure {
        let server: SavedServer
        let pane: Int
        let directory: URL?
        let replacing: NetworkVolume?
        let message: String
    }

    func remount(for directory: URL, in pane: Int) -> Remount? {
        guard let server = reconnectTarget(for: directory), let root = server.mountDirectory,
              let volume = networkVolumes.first(where: { $0.url.path == root.path }),
              let endpoint = volume.endpoint, endpoint == NetworkEndpoint(server.address) else { return nil }
        return Remount(volume: volume, server: server, pane: pane, directory: directory)
    }

    func connect(to server: ServerAddress, asGuest: Bool, remember: Bool,
                 relativePath: [String] = [], replacing volume: NetworkVolume? = nil) async -> ConnectionResult {
        guard !isConnecting else { return .cancelled }
        guard let endpoint = NetworkEndpoint(server.url), AutomaticReconnect.shared.beginManual(endpoint) else {
            return .failed("其他窗口正在连接这台服务器。")
        }
        isConnecting = true
        let request = NetworkMountRequest()
        mountRequest = request
        var cancelled = false
        defer {
            AutomaticReconnect.shared.endManual(endpoint, cancelled: cancelled)
            isConnecting = false
            mountRequest = nil
        }
        let pane = workspace.active
        let tab = workspace.panes[pane].tab
        do {
            let mounted = try await request.mount(server, asGuest: asGuest, replacing: volume)
            if let directory = mounted.first, workspace.active == pane, workspace.panes[pane].tab == tab {
                let destination = relativePath.reduce(directory) { $0.appendingPathComponent($1, isDirectory: true) }
                navigate(to: destination, in: pane)
            }
            if remember || session.servers.contains(where: { NetworkEndpoint($0.address) == NetworkEndpoint(server.url) }) {
                update {
                    if let index = $0.servers.firstIndex(where: { NetworkEndpoint($0.address) == NetworkEndpoint(server.url) }) {
                        if remember { $0.servers[index].asGuest = asGuest }
                        $0.servers[index].mountDirectory = mounted.first
                    } else {
                        $0.servers.append(SavedServer(address: server.url, asGuest: asGuest, mountDirectory: mounted.first))
                    }
                }
            }
            refreshMountedLocations()
            refresh()
            return .connected
        } catch is CancellationError {
            cancelled = true
            return .cancelled
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    func cancelConnection() { mountRequest?.cancel() }

    func reconnectTarget(for directory: URL) -> SavedServer? {
        let remembered = knownShares.values.filter { known in
            !session.servers.contains { $0.mountDirectory?.path == known.mountDirectory?.path }
        }
        return NetworkShare.reconnectTarget(for: directory, volumes: networkVolumes, disks: disks,
                                            servers: session.servers + remembered)
    }

    func restoreNetworkDirectory(in pane: Int, tab: FolderTab, from oldRoot: URL, to newRoot: URL) {
        guard pane < workspace.layout.count, workspace.panes[pane].tab == tab,
              oldRoot.path != newRoot.path, tab.directory.pathComponents.starts(with: oldRoot.pathComponents) else { return }
        let components = tab.directory.pathComponents.dropFirst(oldRoot.pathComponents.count)
        let destination = components.reduce(newRoot) { $0.appendingPathComponent($1, isDirectory: true) }
        update { session in
            guard let i = session.current.panes[pane].tabs.firstIndex(where: { $0.id == tab.id }) else { return }
            session.current.panes[pane].tabs[i].directory = destination
        }
    }

    func reconnect(_ saved: SavedServer, in pane: Int, returningTo directory: URL? = nil,
                   replacing volume: NetworkVolume? = nil) async {
        guard !isConnecting, let server = try? ServerAddress(saved.address.absoluteString) else { return }
        selectPane(pane)
        var relativePath: [String] = []
        if let directory, let root = saved.mountDirectory, directory.pathComponents.starts(with: root.pathComponents) {
            relativePath = Array(directory.pathComponents.dropFirst(root.pathComponents.count))
        }
        if case .failed(let message) = await connect(to: server, asGuest: saved.asGuest, remember: false,
                                                     relativePath: relativePath, replacing: volume) {
            reconnectFailure = ReconnectFailure(server: saved, pane: pane, directory: directory, replacing: volume,
                                                message: "连接 \(server.url.host ?? server.title) 失败。\n\(message)")
        }
    }

    func removeServer(_ address: URL) { update { $0.servers.removeAll { $0.address == address } } }

    func refreshMountedLocations() {
        volumeRefresh?.cancel()
        volumeRefresh = Task { [weak self] in
            let locations = await Task.detached(priority: .utility) { NetworkShare.mountedLocations() }.value
            guard !Task.isCancelled else { return }
            guard let self else { return }
            networkVolumes = locations.network
            disks = locations.disks
            for saved in session.servers {
                if let root = saved.mountDirectory { knownShares[root] = saved }
            }
            for volume in locations.network {
                knownShares[volume.url] = NetworkShare.reconnectTarget(for: volume.url, volumes: [volume],
                                                                      disks: [], servers: session.servers)
            }
            let updates = session.servers.compactMap { saved -> (URL, URL)? in
                guard let endpoint = NetworkEndpoint(saved.address),
                      let volume = locations.network.first(where: { $0.endpoint == endpoint }),
                      saved.mountDirectory?.path != volume.url.path else { return nil }
                return (saved.address, volume.url)
            }
            if !updates.isEmpty {
                update { session in
                    for (address, root) in updates {
                        if let index = session.servers.firstIndex(where: { $0.address == address }) {
                            session.servers[index].mountDirectory = root
                        }
                    }
                }
            }
        }
    }

    func saveWorkspace(named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let snapshot = workspace
        update { $0.saved.append(SavedWorkspace(name: name, workspace: snapshot)) }
    }

    func restoreWorkspace(_ saved: SavedWorkspace) {
        zoomedPane = nil
        history.removeAll()
        update { $0.current = saved.workspace }
    }

    func removeWorkspace(_ id: UUID) { update { $0.saved.removeAll { $0.id == id } } }

    func perform(_ action: FileAction, on sources: [URL], completion: @escaping ([URL]) -> Void = { _ in }) {
        guard !sources.isEmpty, !isWorking else { return }
        isWorking = true
        Task {
            let control = TransferControl()
            let result = await DirectoryBrowser.perform(action, on: sources, control: control, onTransfer: { file, index, progress in
                self.transferStatus = TransferStatus(control: control, moving: action.isMove, file: file, index: index, count: sources.count, progress: progress)
            }) { conflict in
                await self.resolve(conflict)
            }
            completion(result.remaining)
            finish(result.errors)
        }
    }

    private func resolve(_ conflict: DirectoryBrowser.Conflict) async -> DirectoryBrowser.ConflictChoice {
        guard let chooseConflict else { return .stop }
        return await chooseConflict(conflict)
    }

    func compress(_ urls: Set<URL>, in folder: URL) {
        run {
            try ZipArchive.create(from: urls, in: folder)
            return []
        }
    }

    func createFolder(_ name: String, in folder: URL) {
        run {
            try DirectoryBrowser.validateName(name)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: false)
            return []
        }
    }

    func rename(_ url: URL, to name: String) {
        guard name != url.lastPathComponent else { return }
        run {
            try DirectoryBrowser.validateName(name)
            try FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent(name))
            return []
        }
    }

    private func run(_ operation: @escaping @Sendable () throws -> [String]) {
        guard !isWorking else { return }
        isWorking = true
        Task {
            let errors = await Task.detached(priority: .userInitiated) {
                do { return try operation() } catch { return [error.localizedDescription] }
            }.value
            finish(errors)
        }
    }

    private func finish(_ errors: [String]) {
        transferStatus = nil
        isWorking = false
        refresh()
        NotificationCenter.default.post(name: Self.filesChanged, object: self)
        if !errors.isEmpty {
            let summary = errors.prefix(6).joined(separator: "\n")
            operationError = errors.count > 6 ? "\(summary)\n另有 \(errors.count - 6) 项失败。" : summary
        }
    }

    private func update(_ change: (inout Session) -> Void) {
        var updated = session
        change(&updated)
        if canSave {
            do {
                try store.save(updated)
                storeError = nil
            } catch {
                storeError = "无法保存工作区。\(error.localizedDescription)"
            }
        }
        session = updated
    }

    private struct History {
        var back: [URL] = []
        var forward: [URL] = []
    }
}
