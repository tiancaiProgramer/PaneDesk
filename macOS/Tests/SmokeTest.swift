import Foundation

@main @MainActor
struct SmokeTest {
    private static func verifyPermanentDeletion(in root: URL) async throws {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("待删除", isDirectory: true)
        let kept = root.appendingPathComponent("保留.txt")
        try Data("keep".utf8).write(to: kept)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("链接"), withDestinationURL: kept)
        let changed = await DirectoryBrowser.perform(.deletePermanently(volumeID: Data()), on: [folder]) { _ in preconditionFailure() }
        precondition(changed.remaining == [folder] && fm.fileExists(atPath: folder.path))
        var volume = statfs()
        precondition(statfs(root.path, &volume) == 0)
        let id = withUnsafeBytes(of: volume.f_fsid) { Data($0) }
        let result = await DirectoryBrowser.perform(.deletePermanently(volumeID: id), on: [folder]) { _ in preconditionFailure() }
        precondition(result.errors.isEmpty && !fm.fileExists(atPath: folder.path) && fm.fileExists(atPath: kept.path))
        print("PASS: permanent folder deletion preserved link target and rejected changed volume")
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true).standardizedFileURL
        let store = WorkspaceStore(url: root.appendingPathComponent("state/Workspace.json"), home: root)
        let controller = WorkspaceController(store: store)
        let project = root.appendingPathComponent("项目", isDirectory: true)
        let external = root.appendingPathComponent("外接磁盘", isDirectory: true)

        if CommandLine.arguments[1] == "write" {
            controller.setLayout(.grid)
            controller.navigate(to: project, in: 2)
            controller.addTab(in: 2)
            controller.navigate(to: external, in: 2)
            controller.toggleHidden()
            controller.setSort(FileSort(field: .modified, order: .reverse), in: 2)
            controller.saveWorkspace(named: "素材")
            controller.setLayout(.single)
            if let error = controller.storeError { fatalError(error) }
            raise(SIGKILL)
            fatalError("Expected SIGKILL")
        }

        precondition(controller.storeError == nil)
        precondition(controller.workspace.layout == .single)
        precondition(controller.workspace.showsHidden)
        precondition(controller.workspace.panes[2].sort == FileSort(field: .modified, order: .reverse))
        precondition(controller.workspace.panes[0].sort == nil)
        try await verifyPermanentDeletion(in: root)
        verifyFileSorting()
        try verifyCompression(in: root.appendingPathComponent("压缩测试", isDirectory: true))
        precondition(controller.workspace.panes[2].tabs.map(\.directory.path) == [project.path, external.path])
        precondition(controller.workspace.panes[2].tab.directory.path == external.path)
        precondition(controller.session.saved.map(\.name) == ["素材"])
        controller.restoreWorkspace(controller.session.saved[0])
        precondition(controller.workspace.layout == .grid)
        precondition(controller.workspace.active == 2)
        let reloaded = try store.load()
        precondition(reloaded.current == controller.workspace)
        print("PASS: recovered layout, tabs, folders and named workspace after SIGKILL")

        let extra = WorkspaceStore(url: root.appendingPathComponent("secondary/Workspace.json"), home: root, seedURL: store.url)
        let secondWindow = WorkspaceController(store: extra)
        precondition(secondWindow.workspace == controller.workspace)
        secondWindow.navigate(to: root, in: 2)
        let primaryAfterNavigation = try store.load()
        let secondaryAfterNavigation = try extra.load()
        precondition(primaryAfterNavigation.current == controller.workspace)
        precondition(secondaryAfterNavigation.current.panes[2].tab.directory.path == root.path)
        print("PASS: new windows inherit the workspace and save navigation independently")

        secondWindow.selectPane(3)
        var focused: [Int] = []
        let subscription = secondWindow.listFocusRequested.sink { focused.append($0) }
        secondWindow.cyclePane()
        secondWindow.cyclePane(backwards: true)
        precondition(focused == [0, 3] && secondWindow.workspace.active == 3)
        subscription.cancel()
        secondWindow.toggleSidebar()
        let previous = secondWindow.workspace.panes[3].tab
        secondWindow.addTab(in: 3, directory: project)
        precondition(secondWindow.workspace.panes[3].tab.directory == project)
        secondWindow.closeTab(secondWindow.workspace.panes[3].selected, in: 3)
        precondition(secondWindow.workspace.panes[3].tab == previous)
        let restoredWindow = try extra.load()
        precondition(restoredWindow.current.sidebarHidden && !controller.workspace.sidebarHidden)
        secondWindow.navigate(to: previous.directory, in: 3)
        precondition(!secondWindow.canGo(true, in: 3))
        print("PASS: pane focus wraps in both directions, folder tabs preserve the original, and sidebar state is window-local")

        let storedData = try Data(contentsOf: store.url)
        var legacy = try JSONSerialization.jsonObject(with: storedData) as! [String: Any]
        legacy.removeValue(forKey: "servers")
        var oldWorkspace = legacy["current"] as! [String: Any]
        oldWorkspace.removeValue(forKey: "sidebarHidden")
        legacy["current"] = oldWorkspace
        try JSONSerialization.data(withJSONObject: legacy).write(to: store.url)
        var migrated = try store.load()
        precondition(migrated.current == reloaded.current && migrated.servers.isEmpty)

        let smb = try ServerAddress(" smb://NAS.local/文件 素材 ")
        let dav = try ServerAddress("webdavs://files.example.net:8443/dav/")
        let ipv6 = try ServerAddress("http://[::1]:8080/dav/")
        precondition(smb.url.host == "nas.local" && smb.url.lastPathComponent == "文件 素材")
        precondition(dav.url.absoluteString == "https://files.example.net:8443/dav/")
        precondition(ipv6.url.port == 8080)
        for invalid in ["ftp://nas.local/share", "smb:///share", "https://host:99999/dav/",
                        "smb://user:password@nas.local/share", "https://host/dav?token=abc", "http://host/dav#part"] {
            precondition((try? ServerAddress(invalid)) == nil, "Accepted an invalid server address")
        }
        migrated.servers = [SavedServer(address: smb.url, asGuest: false), SavedServer(address: dav.url, asGuest: true),
                            SavedServer(address: URL(string: "smb://user:password@host/share")!, asGuest: false)]
        try store.save(migrated)
        let servers = try store.load().servers
        precondition(servers.map(\.address) == [smb.url, dav.url] && servers.map(\.asGuest) == [false, true])
        print("PASS: validated network addresses and read both old and new workspace formats")

        let mountedAddress = try ServerAddress("https://files.example.net:443/资料/")
        let volume = NetworkVolume(url: URL(fileURLWithPath: "/Volumes/资料"), name: "资料",
                                   endpoint: NetworkEndpoint(mountedAddress.url))
        let addresses = try ["https://FILES.example.net/资料", "https://files.example.net/其他/",
                             "https://files.example.net:8443/资料/", "http://files.example.net/资料/"].map {
            try ServerAddress($0).url
        }
        let savedServers = addresses.map { SavedServer(address: $0, asGuest: false) }
        let unmounted = NetworkShare.unmountedServers(savedServers, volumes: [volume])
        precondition(unmounted.map(\.address) == Array(addresses.dropFirst()))
        precondition(NetworkShare.unmountedServers(savedServers, volumes: []).map(\.address) == addresses)
        print("PASS: merged matching network rows and restored the reconnect entry after unmount")
        let nested = volume.url.appendingPathComponent("子目录", isDirectory: true)
        let saved = SavedServer(address: addresses[0], asGuest: true, mountDirectory: volume.url)
        let reconnect = NetworkShare.reconnectTarget(for: nested, volumes: [], disks: [], servers: [saved])
        precondition(reconnect?.address == saved.address && reconnect?.asGuest == true)
        let reused = MountedDisk(url: volume.url, name: volume.name)
        precondition(NetworkShare.reconnectTarget(for: nested, volumes: [], disks: [reused], servers: [saved]) == nil)
        precondition(NetworkShare.mountAddress("smb://example@host/share")?.url.absoluteString == "smb://host/share")
        try await verifyReconnect(server: dav, root: root)
        try await verifyAutomaticReconnect(server: dav, root: root, model: secondWindow)

        let damaged = Data("{unfinished".utf8)
        try damaged.write(to: store.url)
        let fallback = WorkspaceController(store: store)
        precondition(fallback.storeError != nil)
        fallback.setLayout(.grid)
        let preserved = try Data(contentsOf: store.url)
        precondition(preserved == damaged)
        print("PASS: preserved an unreadable workspace file")

        let folder = root.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("file.txt")
        let target = folder.appendingPathComponent("file.txt")
        let sourceContents = Data("source".utf8)
        let targetContents = Data("destination".utf8)
        try sourceContents.write(to: source)
        try targetContents.write(to: target)

        for action in [FileAction.copy(folder), .move(folder)] {
            let skipped = await DirectoryBrowser.perform(action, on: [source]) { conflict in
                precondition(conflict.canReplace && conflict.target.lastPathComponent == "file.txt")
                return .skip
            }
            precondition(skipped.errors.isEmpty && skipped.remaining == [source])
            let currentSource = try Data(contentsOf: source)
            let currentTarget = try Data(contentsOf: target)
            precondition(currentSource == sourceContents && currentTarget == targetContents)
        }
        let recursive = await DirectoryBrowser.perform(.move(folder), on: [root]) { _ in preconditionFailure() }
        precondition(recursive.errors.count == 1)
        let keep = await DirectoryBrowser.perform(.copy(folder), on: [source]) { _ in .keepBoth }
        precondition(keep.errors.isEmpty)
        let kept = try Data(contentsOf: folder.appendingPathComponent("file 副本.txt"))
        precondition(kept == sourceContents)

        let later = root.appendingPathComponent("later.txt")
        try sourceContents.write(to: later)
        try targetContents.write(to: folder.appendingPathComponent("later.txt"))
        let batch = await DirectoryBrowser.perform(.copy(folder), on: [source, later]) { conflict in
            precondition(conflict.source == source, "同一批次不应再次询问")
            return .applyToAll(.skip)
        }
        precondition(batch.remaining == [source, later] && batch.errors.isEmpty)
        let stopped = await DirectoryBrowser.perform(.move(folder), on: [source, later]) { _ in .stop }
        precondition(stopped.remaining == [source, later] && stopped.errors.isEmpty)
        let replaced = await DirectoryBrowser.perform(.move(folder), on: [source]) { _ in .replace }
        let moved = try Data(contentsOf: target)
        precondition(moved == sourceContents && replaced.errors.isEmpty && !FileManager.default.fileExists(atPath: source.path))

        try targetContents.write(to: source)
        let both = await DirectoryBrowser.perform(.move(folder), on: [source]) { _ in .keepBoth }
        let second = try Data(contentsOf: folder.appendingPathComponent("file 副本 2.txt"))
        let unchanged = try Data(contentsOf: target)
        precondition(both.errors.isEmpty && second == targetContents && unchanged == sourceContents)
        try sourceContents.write(to: source)
        let changed = await DirectoryBrowser.perform(.move(folder), on: [source]) { _ in
            try! targetContents.write(to: target, options: .atomic)
            return .replace
        }
        let protected = try Data(contentsOf: target)
        precondition(changed.remaining == [source] && changed.errors.count == 1 && protected == targetContents)

        let missing = await DirectoryBrowser.perform(.move(folder), on: [source]) { _ in
            try! FileManager.default.removeItem(at: source)
            return .replace
        }
        let preservedTarget = try Data(contentsOf: target)
        precondition(missing.errors.count == 1 && preservedTarget == targetContents)
        print("PASS: handled skip, stop, keep both, replace, duplicate names and changed conflict targets")

        try await verifySearch(in: root.appendingPathComponent("search", isDirectory: true))
    }

    private static func verifyCompression(in folder: URL) throws {
        let fm = FileManager.default
        let tree = folder.appendingPathComponent("资料", isDirectory: true)
        try fm.createDirectory(at: tree.appendingPathComponent("空目录"), withIntermediateDirectories: true)
        let nested = tree.appendingPathComponent(".记录")
        let file = folder.appendingPathComponent("-清单 1.txt")
        let payload = Data("文件内容".utf8)
        try payload.write(to: file)
        try payload.write(to: nested)
        let link = tree.appendingPathComponent("链接")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: ".记录")

        let single = try ZipArchive.create(from: [file], in: folder)
        precondition(single.lastPathComponent == "-清单 1.txt.zip")
        let dirZip = try ZipArchive.create(from: [tree], in: folder)
        precondition(dirZip.lastPathComponent == "资料.zip")
        let existing = folder.appendingPathComponent("归档.zip")
        try payload.write(to: existing)
        let archive = try ZipArchive.create(from: [tree, file], in: folder)
        precondition(archive.lastPathComponent == "归档 2.zip")
        let preserved = try Data(contentsOf: existing)
        precondition(preserved == payload)

        for (index, zip) in [single, dirZip, archive].enumerated() {
            let unpack = folder.appendingPathComponent("解包-\(index)")
            try fm.createDirectory(at: unpack, withIntermediateDirectories: false)
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            task.arguments = ["-x", "-k", zip.path, unpack.path]
            try task.run()
            task.waitUntilExit()
            precondition(task.terminationStatus == 0)
            if zip != dirZip {
                let extracted = try Data(contentsOf: unpack.appendingPathComponent(file.lastPathComponent))
                precondition(extracted == payload)
            }
            if zip != single {
                let extracted = try Data(contentsOf: unpack.appendingPathComponent("资料/.记录"))
                let target = try fm.destinationOfSymbolicLink(atPath: unpack.appendingPathComponent("资料/链接").path)
                precondition(extracted == payload && target == ".记录")
                precondition(fm.fileExists(atPath: unpack.appendingPathComponent("资料/空目录").path))
            }
        }
        let before = try Set(fm.contentsOfDirectory(atPath: folder.path))
        do {
            try ZipArchive.create(from: [file, folder.appendingPathComponent("不存在")], in: folder)
            preconditionFailure("Should reject a partial archive")
        } catch {
            let after = try Set(fm.contentsOfDirectory(atPath: folder.path))
            precondition(before == after)
        }
        print("PASS: ZIP round trips for files, folders and multi-selection, naming conflicts and failure cleanup")
    }

    private static func verifyFileSorting() {
        func entry(_ name: String, _ folder: Bool, _ size: Int?, _ kind: String, _ time: Double?) -> FileEntry {
            FileEntry(url: URL(fileURLWithPath: "/test/" + name), name: name, isFolder: folder,
                      type: nil, bytes: size, kind: kind,
                      modified: time.map { Date(timeIntervalSince1970: $0) },
                      created: time.map { Date(timeIntervalSince1970: 100 - $0) })
        }
        let folder = entry("Folder", true, nil, "Folder", 0)
        let small = entry("10.txt", false, 2, "Text", 90)
        let large = entry("2.png", false, 30, "Image", 50)
        let unknown = entry("other", false, nil, "Unknown", nil)
        for field in FileSort.Field.allCases {
            for direction in [SortOrder.forward, .reverse] {
                let sorted = [small, unknown, large, folder].sorted(using: FileSort(field: field, order: direction))
                precondition(sorted.first?.isFolder == true)
                let pair = sorted.filter { $0.id == small.id || $0.id == large.id }
                let smallFirst = field == .size || field == .created
                precondition(pair[0].id == ((direction == .forward) == smallFirst ? small.id : large.id))
                if [.size, .created, .modified].contains(field) { precondition(sorted.last?.id == unknown.id) }
            }
        }
        print("PASS: five per-pane sort fields in both directions with folders first and missing metadata last")
    }

    private struct MountStub: NetworkMountDriver {
        typealias Report = @Sendable (Int32, [String]) -> Void
        let calls: AsyncStream<Report>.Continuation
        var cancelled: AsyncStream<Void>.Continuation? = nil
        func start(_ server: ServerAddress, asGuest: Bool, completion: @escaping Report) { calls.yield(completion) }
        func cancel() { cancelled?.yield(()) }
    }

    private static func verifyAutomaticReconnect(server: ServerAddress, root: URL, model: WorkspaceController) async throws {
        let (stream, calls) = AsyncStream<MountStub.Report>.makeStream()
        var reports = stream.makeAsyncIterator()
        let driver = MountStub(calls: calls)
        var attempts = 0
        let old = URL(fileURLWithPath: "/Volumes/AutoTest-" + UUID().uuidString, isDirectory: true)
        let saved = SavedServer(address: server.url, asGuest: false, mountDirectory: old)
        let stale = NetworkVolume(url: old, name: "fixture", endpoint: NetworkEndpoint(server.url))
        let recovery = AutomaticReconnect(checkInterval: .seconds(30), firstRetry: .milliseconds(20),
                                          probe: { _ in .disconnected(stale) }, makeRequest: {
            attempts += 1
            return NetworkMountRequest(driver: driver)
        })
        let endpoint = NetworkEndpoint(server.url)!
        precondition(recovery.beginManual(endpoint))
        var first = recovery.observe(saved).makeAsyncIterator()
        var second = recovery.observe(saved).makeAsyncIterator()
        precondition(!recovery.beginManual(endpoint) && attempts == 0)
        recovery.endManual(endpoint)
        let failed = await reports.next()!
        failed(ETIMEDOUT, [])
        let retried = await reports.next()!
        precondition(attempts == 2)
        retried(0, [root.path])
        for i in 0..<2 {
            while true {
                let event = i == 0 ? await first.next() : await second.next()
                guard let event else { fatalError("Observer ended before recovery") }
                if case .available(let url) = event {
                    precondition(url.path == root.path)
                    break
                }
            }
        }
        let subfolder = old.appendingPathComponent("资料", isDirectory: true)
        model.navigate(to: subfolder, in: 0)
        let tab = model.workspace.panes[0].tab
        model.selectPane(1)
        model.restoreNetworkDirectory(in: 0, tab: tab, from: old, to: root)
        precondition(model.workspace.active == 1 && model.workspace.panes[0].tab.directory.path == root.path + "/资料")
        model.restoreNetworkDirectory(in: 0, tab: tab, from: old, to: root.appendingPathComponent("late"))
        precondition(model.workspace.panes[0].tab.directory.path == root.path + "/资料")
        precondition(recovery.beginManual(endpoint))
        recovery.endManual(endpoint, cancelled: true)
        try await Task.sleep(for: .milliseconds(70))
        precondition(attempts == 2)
        let (cancellations, cancelNotice) = AsyncStream<Void>.makeStream()
        var stopped = cancellations.makeAsyncIterator()
        let cancellableDriver = MountStub(calls: calls, cancelled: cancelNotice)
        let detached = AutomaticReconnect(checkInterval: .milliseconds(10), firstRetry: .milliseconds(5),
                                          probe: { _ in .disconnected(nil) }, makeRequest: {
            NetworkMountRequest(driver: cancellableDriver)
        })
        let watcher = Task { for await _ in detached.observe(saved) {} }
        let late = await reports.next()!
        watcher.cancel()
        _ = await stopped.next()
        late(0, [root.path])
        var authAttempts = 0
        let auth = AutomaticReconnect(checkInterval: .milliseconds(10), firstRetry: .milliseconds(5),
                                      probe: { _ in .disconnected(nil) }, makeRequest: {
            authAttempts += 1
            return NetworkMountRequest(driver: driver)
        })
        var messages = auth.observe(saved).makeAsyncIterator()
        let denied = await reports.next()!
        denied(EAUTH, [])
        while let status = await messages.next() {
            if case .message(let text) = status, text.contains("重新登录") { break }
        }
        try await Task.sleep(for: .milliseconds(45))
        precondition(authAttempts == 1)
        print("PASS: two observers automatically retried one failed mount, restored the subfolder without stealing focus, and respected manual cancellation")
        print("PASS: leaving the last network view cancels its pending mount, and authentication failures do not repeat login attempts")
    }

    private static func verifyReconnect(server: ServerAddress, root: URL) async throws {
        let (stream, calls) = AsyncStream<MountStub.Report>.makeStream()
        var reports = stream.makeAsyncIterator()
        let driver = MountStub(calls: calls)
        let stalled = NetworkMountRequest(driver: driver, timeout: .milliseconds(40))
        let timeout = Task { try await stalled.mount(server, asGuest: false) }
        let late = await reports.next()!
        guard case .failure(let error) = await timeout.result, error.localizedDescription.contains("超时") else {
            fatalError("A missing native callback must time out")
        }
        let cancelled = NetworkMountRequest(driver: driver)
        let pending = Task { try await cancelled.mount(server, asGuest: false) }
        let afterCancel = await reports.next()!
        cancelled.cancel()
        guard case .failure(let error) = await pending.result, error is CancellationError else {
            fatalError("Cancellation must release the caller without a native callback")
        }
        let retry = NetworkMountRequest(driver: driver)
        let vanished = NetworkVolume(url: URL(fileURLWithPath: "/Volumes/test-" + UUID().uuidString),
                                     name: "Unmounted", endpoint: NetworkEndpoint(server.url))
        let result = Task { try await retry.mount(server, asGuest: false, replacing: vanished) }
        let report = await reports.next()!
        late(EACCES, [])
        afterCancel(-128, [])
        report(0, [root.path])
        let opened = try await result.value
        precondition(opened.first?.path == root.path)
        let local = NetworkVolume(url: URL(fileURLWithPath: "/", isDirectory: true), name: "Local",
                                  endpoint: NetworkEndpoint(server.url))
        do {
            _ = try await NetworkMountRequest(driver: driver).mount(server, asGuest: false, replacing: local)
            fatalError("A local disk must never be ejected as a network volume")
        } catch { precondition(error.localizedDescription.contains("挂载卷已变化")) }
        let stale = NetworkMountRequest(driver: driver)
        let unavailable = Task { try await stale.mount(server, asGuest: false) }
        let existing = await reports.next()!
        existing(EEXIST, [root.appendingPathComponent("missing-mount").path])
        guard case .failure(let error) = await unavailable.result, error.localizedDescription.contains("无法读取") else {
            fatalError("A stale mount cannot be reported as connected")
        }
        print("PASS: timed out and cancelled stalled mounts, retried despite late callbacks, and rejected an unreadable mount")
    }

    private static func verifySearch(in root: URL) async throws {
        let manager = FileManager.default
        let subfolder = root.appendingPathComponent("Projects", isDirectory: true)
            .appendingPathComponent("Nested", isDirectory: true)
        let hidden = root.appendingPathComponent(".private", isDirectory: true)
        for directory in [subfolder, hidden] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data().write(to: root.appendingPathComponent("Report.md"))
        try Data().write(to: subfolder.appendingPathComponent("report.txt"))
        try Data().write(to: hidden.appendingPathComponent("report.csv"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("loop"), withDestinationURL: root)

        var names: [String] = []
        let summary = try await DirectoryBrowser.search(in: root, matching: " REPORT ", showsHidden: false) {
            names.append(contentsOf: $0.map { $0.url.lastPathComponent })
        }
        precondition(names.sorted() == ["Report.md", "report.txt"] && !summary.truncated && summary.skipped == 0)

        names = []
        _ = try await DirectoryBrowser.search(in: root, matching: "report", showsHidden: true) {
            names.append(contentsOf: $0.map { $0.url.lastPathComponent })
        }
        precondition(names.sorted() == ["Report.md", "report.csv", "report.txt"])

        var folder: DirectoryBrowser.SearchMatch?
        _ = try await DirectoryBrowser.search(in: root, matching: "Nested", showsHidden: false) { folder = $0.first }
        precondition(folder?.isFolder == true && folder?.url.resolvingSymlinksInPath().path == subfolder.resolvingSymlinksInPath().path)

        names = []
        let limited = try await DirectoryBrowser.search(in: root, matching: "report", showsHidden: true, limit: 2) {
            names.append(contentsOf: $0.map { $0.url.lastPathComponent })
        }
        precondition(names.count == 2 && limited.truncated)

        let missing = root.appendingPathComponent("missing")
        do {
            _ = try await DirectoryBrowser.search(in: missing, matching: "report", showsHidden: false) { _ in }
            preconditionFailure("Searching a missing directory should report an error")
        } catch is CocoaError {}
        print("PASS: searched nested names, respected hidden folders and limits, and reported an unavailable root")
    }
}
