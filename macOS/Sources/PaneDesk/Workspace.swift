import Foundation

enum PaneLayout: String, CaseIterable, Codable, Identifiable {
    case single, columns, rows, three, grid

    var id: Self { self }

    var title: String {
        switch self {
        case .single: "单栏"
        case .columns: "左右双栏"
        case .rows: "上下双栏"
        case .three: "三栏"
        case .grid: "四栏"
        }
    }

    var icon: String {
        switch self {
        case .single: "rectangle"
        case .columns: "rectangle.split.2x1"
        case .rows: "rectangle.split.1x2"
        case .three: "rectangle.split.3x1"
        case .grid: "square.grid.2x2"
        }
    }

    var count: Int {
        switch self {
        case .single: 1
        case .columns, .rows: 2
        case .three: 3
        case .grid: 4
        }
    }
}

struct FolderTab: Codable, Identifiable, Equatable {
    var id = UUID()
    var directory: URL
}

struct PaneState: Codable, Equatable {
    var tabs: [FolderTab]
    var sort: FileSort?
    var selected: UUID

    init(directory: URL) {
        let tab = FolderTab(directory: directory)
        tabs = [tab]
        selected = tab.id
    }

    var tab: FolderTab {
        tabs.first(where: { $0.id == selected }) ?? tabs[0]
    }

    mutating func validate(defaultDirectory: URL) {
        tabs = tabs.filter { $0.directory.isFileURL && $0.directory.path.hasPrefix("/") }
        if tabs.isEmpty { tabs = [FolderTab(directory: defaultDirectory)] }
        if !tabs.contains(where: { $0.id == selected }) { selected = tabs[0].id }
    }
}

struct Workspace: Codable, Equatable {
    var layout: PaneLayout = .columns
    var panes: [PaneState]
    var active = 0
    var showsHidden = false
    var sidebarHidden = false

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        layout = try values.decode(PaneLayout.self, forKey: .layout)
        panes = try values.decode([PaneState].self, forKey: .panes)
        active = try values.decode(Int.self, forKey: .active)
        showsHidden = try values.decode(Bool.self, forKey: .showsHidden)
        sidebarHidden = try values.decodeIfPresent(Bool.self, forKey: .sidebarHidden) ?? false
    }

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        panes = ["", "Downloads", "Documents", "Desktop"].map { name in
            PaneState(directory: name.isEmpty ? home : home.appendingPathComponent(name, isDirectory: true))
        }
    }

    mutating func validate(home: URL) {
        panes = Array(panes.prefix(4))
        while panes.count < 4 { panes.append(PaneState(directory: home)) }
        for index in panes.indices { panes[index].validate(defaultDirectory: home) }
        active = min(max(active, 0), layout.count - 1)
    }
}

struct SavedWorkspace: Codable, Identifiable {
    var id = UUID()
    var name: String
    var workspace: Workspace
}

struct SavedServer: Codable, Identifiable, Equatable {
    var id: URL { address }
    var address: URL
    var asGuest: Bool
    var mountDirectory: URL?
}

struct Session: Codable {
    var current: Workspace
    var saved: [SavedWorkspace] = []
    var bookmarks: [URL] = []
    var servers: [SavedServer] = []

    init(current: Workspace) { self.current = current }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        current = try values.decode(Workspace.self, forKey: .current)
        saved = try values.decode([SavedWorkspace].self, forKey: .saved)
        bookmarks = try values.decode([URL].self, forKey: .bookmarks)
        let stored = try values.decodeIfPresent([SavedServer].self, forKey: .servers) ?? []
        var seen: Set<URL> = []
        servers = stored.compactMap { server in
            guard let address = try? ServerAddress(server.address.absoluteString),
                  seen.insert(address.url).inserted else { return nil }
            return SavedServer(address: address.url, asGuest: server.asGuest,
                               mountDirectory: server.mountDirectory.flatMap {
                                   $0.isFileURL && $0.deletingLastPathComponent().path == "/Volumes" ? $0 : nil
                               })
        }
    }
}

struct WorkspaceStore {
    let url: URL
    var home = FileManager.default.homeDirectoryForCurrentUser
    var seedURL: URL?

    static func local() -> Self {
        let library = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return Self(url: library.appendingPathComponent("PaneDesk/Workspace.json"))
    }

    static func local(window id: UUID) -> Self {
        let primary = local().url
        let path = primary.deletingLastPathComponent().appendingPathComponent("Windows", isDirectory: true)
            .appendingPathComponent(id.uuidString + ".json")
        return Self(url: path, seedURL: primary)
    }

    func load() throws -> Session {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            if let seedURL, let seed = try? WorkspaceStore(url: seedURL, home: home).load() { return seed }
            return Session(current: Workspace(home: home))
        }
        var session = try JSONDecoder().decode(Session.self, from: data)
        session.current.validate(home: home)
        for index in session.saved.indices { session.saved[index].workspace.validate(home: home) }
        session.bookmarks = session.bookmarks.filter { $0.isFileURL && $0.path.hasPrefix("/") }
        return session
    }

    func save(_ session: Session) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(session)
        try data.write(to: url, options: .atomic)
    }
}
