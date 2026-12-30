import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
private enum FileCut {
    // Only a cut made by this running app can turn ordinary paste into a move.
    static let marker = NSPasteboard.PasteboardType("local.panedesk.cut-" + UUID().uuidString.lowercased())

    static func providers(_ urls: Set<URL>) -> [NSItemProvider] {
        urls.map {
            let provider = NSItemProvider(object: $0 as NSURL)
            provider.registerDataRepresentation(forTypeIdentifier: marker.rawValue, visibility: .all) { reply in
                reply(Data([1]), nil)
                return nil
            }
            return provider
        }
    }

    static func write(_ urls: Set<URL>, cut: Bool = true, to board: NSPasteboard = .general) {
        guard !urls.isEmpty else { return }
        let files = urls.sorted { $0.path < $1.path }
        let items = files.map { url in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            if cut { item.setData(Data([1]), forType: marker) }
            return item
        }
        board.clearContents()
        board.writeObjects(items)
    }
}

@MainActor
struct FolderPane: View {
    @ObservedObject var model: WorkspaceController
    let quickLook: FileQuickLook
    let index: Int

    @State private var entries: [FileEntry] = []
    @State private var selection: Set<URL> = []
    @State private var loaded: ListingKey?
    @State private var loadError: String?
    @State private var infoItem: FileEntry?
    @State private var filter = ""
    @State private var path = ""
    @State private var newFolderParent: URL?
    @State private var showsPathEditor = false
    @State private var name = ""
    @State private var pendingTrash: [URL] = []
    @State private var confirmTrash = false
    @State private var deleteVolumeID: Data?
    @State private var dropTargeted = false
    @AppStorage(AutomaticReconnect.preference) private var autoReconnect = true
    @State private var recoveryMessage: String?
    @State private var recoveryRevision = 0
    @FocusState private var editingPath: Bool
    @FocusState private var listFocused: Bool
    @FocusState private var editingFilter: Bool

    private var pane: PaneState { model.workspace.panes[index] }
    @State private var freeBytes: Int64?
    @State private var refreshing = false
    @State private var springSource: URL?
    @State private var springDrag: Int?
    private var viewKey: String { "PaneDesk.list.\(index)." + directory.path }
    private var sort: FileSort {
        if let data = UserDefaults.standard.data(forKey: viewKey + ".sort"),
           let saved = try? JSONDecoder().decode(FileSort.self, from: data) { return saved }
        return pane.sort ?? FileSort()
    }
    private func changeSort(_ value: FileSort) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: viewKey + ".sort")
        model.setSort(value, in: index)
        entries.sort(using: value)
    }
    private var network: Bool {
        model.networkVolumes.contains { directory.pathComponents.starts(with: $0.url.pathComponents) }
    }
    private var selectionSummary: String {
        if selection.isEmpty { return "\(displayed.count) 项" }
        let bytes = entries.lazy.filter { selection.contains($0.url) }.compactMap(\.bytes)
        let total = bytes.reduce(Int64(0)) { $0 + Int64($1) }
        let summary = "已选 \(selection.count) 项"
        return bytes.isEmpty ? summary : summary + " · " + total.formatted(.byteCount(style: .file))
    }
    private var tab: FolderTab { pane.tab }
    private var directory: URL { tab.directory }
    private var isActive: Bool { model.workspace.active == index }
    private var paneChrome: Color { Color(nsColor: .windowBackgroundColor) }
    private var key: ListingKey {
        ListingKey(directory: directory, showsHidden: model.workspace.showsHidden, revision: model.revision,
                   recoveryRevision: recoveryRevision)
    }
    private struct WatchKey: Equatable {
        let tab: FolderTab
        let server: URL?
        let guest: Bool
    }
    private var watchedServer: SavedServer? { autoReconnect ? model.reconnectTarget(for: directory) : nil }
    private var displayed: [FileEntry] {
        guard loaded?.directory == directory else { return [] }
        return filter.isEmpty ? entries : entries.filter { $0.name.localizedStandardContains(filter) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            tabs
            Divider()
            listing
            Divider()
            footer
        }
        .background(paneChrome)
        .background(ClickObserver { model.selectPane(index) })
        .onReceive(model.listFocusRequested) { target in
            if target == index { listFocused = true }
        }
        .onReceive(model.newFolderRequested) { target in
            if target == index { beginNewFolder() }
        }
        .onChange(of: sort) { _, value in
            if loaded?.directory == directory { entries.sort(using: value) }
        }
        .task(id: key) { await load(key) }
        .task(id: directory) {
            let folder = directory
            if network || (folder.path.hasPrefix("/Volumes/") && !model.disks.contains { $0.url.path != "/" && folder.pathComponents.starts(with: $0.url.pathComponents) }) {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(12)) } catch { return }
                    if !model.isWorking && !refreshing && NSApp.isActive { recoveryRevision += 1 }
                }
            } else {
                let events = await Task.detached { FolderRefresh.events(in: folder) }.value
                for await _ in events {
                    do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                    if !model.isWorking { recoveryRevision += 1 }
                }
            }
        }
        .onReceive(model.fileShortcut) { code in
            guard isActive else { return }
            switch code {
            case 9: pasteFiles()
            case 37: beginEditingPath()
            case 120: if selection.count == 1, let file = selection.first { rename(file) }
            case 98, 97:
                let choices = (0..<model.workspace.layout.count).filter {
                    $0 != index && model.workspace.panes[$0].tab.directory.path != directory.path
                }
                guard !selection.isEmpty else { return }
                if choices.count > 1 {
                    let picker = NSAlert()
                    picker.messageText = code == 98 ? "复制到哪个窗格？" : "移动到哪个窗格？"
                    for target in choices {
                        picker.addButton(withTitle: "第 \(target + 1) 栏 · " + model.workspace.panes[target].tab.directory.path)
                    }
                    picker.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
                    let offset = picker.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                    guard choices.indices.contains(offset) else { return }
                    let destination = model.workspace.panes[choices[offset]].tab.directory
                    model.perform(code == 98 ? .copy(destination) : .move(destination), on: Array(selection))
                } else if let target = choices.first {
                    let destination = model.workspace.panes[target].tab.directory
                    model.perform(code == 98 ? .copy(destination) : .move(destination), on: Array(selection))
                } else { model.operationError = "请先在其他栏打开目标目录。" }
            case 101: beginNewFolder()
            case 100:
                if !selection.isEmpty {
                    pendingTrash = Array(selection)
                    deleteVolumeID = nil
                    confirmTrash = true
                }
            case 2: model.perform(.copy(directory, duplicateInPlace: true), on: Array(selection))
            default: break
            }
        }
        .task(id: WatchKey(tab: tab, server: watchedServer?.address, guest: watchedServer?.asGuest ?? false)) {
            recoveryMessage = nil
            guard let server = watchedServer, let oldRoot = server.mountDirectory else { return }
            let original = tab
            for await status in AutomaticReconnect.shared.observe(server) {
                guard !Task.isCancelled, model.workspace.panes[index].tab == original else { return }
                switch status {
                case .message(let text): recoveryMessage = text
                case .available(let root):
                    if recoveryMessage != nil || loadError != nil { recoveryRevision += 1 }
                    recoveryMessage = nil
                    model.restoreNetworkDirectory(in: index, tab: original, from: oldRoot, to: root)
                }
            }
        }
        .onChange(of: tab.id) { _, _ in
            filter = ""
            selection = []
        }
        .onChange(of: directory, initial: true) { _, directory in
            path = directory.path
            filter = ""
            selection = []
        }
        .onChange(of: filter) { _, value in
            if !value.isEmpty {
                selection.formIntersection(displayed.map(\.url))
            }
        }
        .onChange(of: listFocused) { _, focused in
            if focused { model.selectPane(index) }
        }
        .onChange(of: selection) { _, _ in updatePreview() }
        .onChange(of: isActive) { _, active in if active { updatePreview() } }
        .sheet(item: $infoItem) { entry in
            VStack(alignment: .leading, spacing: 12) {
                Text(entry.name).font(.headline).textSelection(.enabled)
                LabeledContent("种类", value: entry.kind)
                if let bytes = entry.bytes { LabeledContent("大小", value: Int64(bytes).formatted(.byteCount(style: .file))) }
                LabeledContent("位置", value: entry.url.deletingLastPathComponent().path)
                if let date = entry.created { LabeledContent("创建日期", value: date.formatted()) }
                if let date = entry.modified { LabeledContent("修改日期", value: date.formatted()) }
                HStack { Spacer(); Button("完成") { infoItem = nil }.keyboardShortcut(.defaultAction) }
            }.textSelection(.enabled).padding(20).frame(minWidth: 360, idealWidth: 420)
        }
        .alert("新建文件夹", isPresented: Binding(
            get: { newFolderParent != nil }, set: { if !$0 { newFolderParent = nil } }
        ), presenting: newFolderParent) { parent in
            TextField("名称", text: $name)
            Button("确定") { model.createFolder(name, in: parent) }
            Button("取消", role: .cancel) {}
        }
        .alert(deleteVolumeID == nil ? "移到废纸篓？" : "永久删除所选项目？", isPresented: $confirmTrash) {
            Button(deleteVolumeID == nil ? "移到废纸篓" : "永久删除", role: .destructive) {
                let action = deleteVolumeID.map { FileAction.deletePermanently(volumeID: $0) } ?? .trash
                model.perform(action, on: pendingTrash)
            }
            Button("取消", role: .cancel) {}
        } message: {
            if deleteVolumeID != nil, let first = pendingTrash.first {
                let subject = pendingTrash.count == 1 ? "“" + first.lastPathComponent + "”" : "所选的 \(pendingTrash.count) 项"
                Text("将从 \(first.deletingLastPathComponent().path) 删除\(subject)，包括所选文件夹中的内容。此操作无法从 Mac 废纸篓撤销。")
            } else {
                Text("所选的 \(pendingTrash.count) 项将移到系统废纸篓。")
            }
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            Button { model.go(true, in: index) } label: { Image(systemName: "chevron.left") }
                .disabled(!model.canGo(true, in: index)).help("后退").accessibilityLabel("后退")
            Button { model.go(false, in: index) } label: { Image(systemName: "chevron.right") }
                .disabled(!model.canGo(false, in: index)).help("前进").accessibilityLabel("前进")
            Button { model.navigate(to: directory.deletingLastPathComponent(), in: index) } label: {
                Image(systemName: "arrow.up")
            }
            .disabled(directory.path == "/").help("上一级").accessibilityLabel("上一级")
            if showsPathEditor {
                TextField("目录路径", text: $path)
                    .multilineTextAlignment(.leading)
                    .font(.system(.callout, design: .monospaced))
                    .focused($editingPath)
                    .onAppear { editingPath = true }
                    .onChange(of: editingPath) { _, editing in
                        if editing {
                            Task { @MainActor in
                                await Task.yield()
                                guard editingPath, let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                                      editor.isFieldEditor, editor.string == path else { return }
                                editor.selectAll(nil)
                            }
                        } else {
                            showsPathEditor = false
                        }
                    }
                    .onSubmit(openPath)
                    .onExitCommand { showsPathEditor = false }
                    .background(ClickObserver(outside: true) { showsPathEditor = false })
            } else {
                DirectoryBreadcrumb(directory: directory, editPath: beginEditingPath) {
                    model.navigate(to: $0, in: index)
                }
                Button(action: beginEditingPath) { Image(systemName: "pencil") }
                    .accessibilityLabel("编辑路径").help("编辑完整路径")
            }
            if model.workspace.layout.count > 1 {
                Button { model.toggleZoom(index) } label: {
                    Image(systemName: model.zoomedPane == nil ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
                }.help(model.zoomedPane == nil ? "放大窗格" : "还原窗格")
            }
            Button(action: beginNewFolder) { Label("新建", systemImage: "folder.badge.plus") }
                .fixedSize().accessibilityLabel("新建文件夹").help("新建文件夹（⇧⌘N）")
                .disabled(model.isWorking)
            Menu {
                sortMenu
                Button("选择文件夹…", action: chooseFolder)
                reconnectButton
                Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([directory]) }
                Button("新建文件夹…", action: beginNewFolder).disabled(model.isWorking)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .accessibilityLabel("目录操作")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(alignment: .leading) {
            if isActive { Rectangle().fill(Color.accentColor).frame(width: 3) }
        }
        .background {
            paneChrome.overlay {
                if isActive { Color.accentColor.opacity(0.10) }
            }
        }
    }

    private var tabs: some View {
        HStack(spacing: 5) {
            GeometryReader { bounds in
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 4) {
                            ForEach(pane.tabs) { item in
                                HStack(spacing: 4) {
                                    Button {
                                        model.selectTab(item.id, in: index)
                                    } label: {
                                        Text(item.directory.lastPathComponent.isEmpty ? "/" : item.directory.lastPathComponent)
                                            .lineLimit(1)
                                            .frame(maxWidth: 110, alignment: .leading)
                                    }
                                    .help(item.directory.path)
                                    if pane.tabs.count > 1 {
                                        Button { model.closeTab(item.id, in: index) } label: {
                                            Image(systemName: "xmark").font(.system(size: 8, weight: .semibold))
                                        }
                                        .accessibilityLabel("关闭标签")
                                    }
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(item.id == pane.selected
                                            ? (isActive ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.07))
                                            : .clear,
                                            in: RoundedRectangle(cornerRadius: 5))
                                .id(item.id)
                            }
                            Color.clear
                                .frame(minWidth: 12, maxWidth: .infinity)
                                .frame(height: 33)
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) { model.toggleZoom(index) }
                        }
                        .frame(minWidth: bounds.size.width, alignment: .leading)
                    }
                    .scrollIndicators(.hidden)
                    .onChange(of: pane.selected, initial: true) { _, id in proxy.scrollTo(id) }
                }
            }
            Button { model.addTab(in: index) } label: { Image(systemName: "plus") }
                .help("新建标签").accessibilityLabel("新建标签")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .frame(height: 33)
    }

    private var listing: some View {
        Table(of: FileEntry.self, selection: $selection, sortOrder: Binding(
            get: { [sort] }, set: { if let value = $0.first { changeSort(value) } }
        )) {
            TableColumn("名称", sortUsing: FileSort(field: .name)) { entry in
                let icon = NSWorkspace.shared.icon(for: entry.isFolder ? .folder : entry.type ?? .item)
                Label {
                    Text(entry.name).lineLimit(1)
                } icon: {
                    Image(nsImage: icon)
                        .resizable().frame(width: 17, height: 17)
                        .background(FileQuickLook.Anchor(quickLook: quickLook,
                                                        item: .init(pane: index, url: entry.url), image: icon))
                }
            }
            .width(min: 135, ideal: 220)
            TableColumn("大小", sortUsing: FileSort(field: .size)) { entry in
                if let bytes = entry.bytes {
                    Text(Int64(bytes).formatted(.byteCount(style: .file)))
                        .foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
            }
            .width(min: 65, ideal: 80, max: 100)
            TableColumn("修改日期", sortUsing: FileSort(field: .modified)) { entry in
                Text(entry.modified?.formatted(date: .abbreviated, time: .shortened) ?? "—").lineLimit(1)
            }.width(min: 100, ideal: 145)
            TableColumn("种类", sortUsing: FileSort(field: .kind)) { entry in
                Text(entry.kind).lineLimit(1)
            }.width(min: 65, ideal: 100)
            TableColumn("创建日期", sortUsing: FileSort(field: .created)) { entry in
                Text(entry.created?.formatted(date: .abbreviated, time: .shortened) ?? "—").lineLimit(1)
            }.width(min: 100, ideal: 145)
        } rows: {
            ForEach(displayed) { entry in
                let row = TableRow(entry).itemProvider { NSItemProvider(object: entry.url as NSURL) }
                if entry.isFolder {
                    row.dropDestination(for: URL.self) { urls in
                        guard !model.isWorking, loaded?.directory == directory, loadError == nil else { return }
                        let sources = urls.filter { $0.isFileURL && $0.standardizedFileURL.path != entry.url.standardizedFileURL.path }
                        guard !sources.isEmpty else { return }
                        let local = sources.allSatisfy { $0.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path }
                        let move = local && !NSEvent.modifierFlags.contains(.option)
                        model.perform(move ? .move(entry.url) : .copy(entry.url), on: sources)
                    }
                } else {
                    row
                }
            }
            .onInsert(of: [.fileURL]) { _, providers in
                receiveDroppedFiles(providers)
            }
        }
        .alternatingRowBackgrounds()
        .background(ListState(key: viewKey, ready: loaded?.directory == directory, up: {
            if (model.zoomedPane == nil || model.zoomedPane == index) && directory.path != "/" { model.navigate(to: directory.deletingLastPathComponent(), in: index) }
        }, hover: { row in
            guard !model.isWorking, model.zoomedPane == nil || model.zoomedPane == index,
                  displayed.indices.contains(row), displayed[row].isFolder else { return }
            let folder = displayed[row].url
            guard !selection.contains(folder) else { return }
            let drag = NSPasteboard(name: .drag).changeCount
            if springDrag != drag {
                springSource = directory
                springDrag = drag
            }
            model.navigate(to: folder, in: index)
        }))
        .background(Color(nsColor: .textBackgroundColor))
        .contextMenu(forSelectionType: URL.self) { selected in
            fileMenu(selected)
        } primaryAction: { selected in
            if let url = selected.first, selected.count == 1 { open(url) }
        }
        .onCopyCommand(perform: selection.isEmpty ? nil : {
            selection.map { NSItemProvider(object: $0 as NSURL) }
        })
        .onCutCommand(perform: selection.isEmpty || model.isWorking ? nil : { FileCut.providers(selection) })
        .onPasteCommand(of: [.fileURL]) { _ in pasteFiles() }
        .onReceive(model.copyRequested) { target in
            if target == index { FileCut.write(selection, cut: false) }
        }
        .onReceive(model.movePasteRequested) { target in
            if target == index { pasteFiles(forceMove: true) }
        }
        .focused($listFocused)
        .onKeyPress(.space, phases: .down) { _ in
            guard let url = selection.first, selection.count == 1 else { return .ignored }
            quickLook.show(.init(pane: index, url: url), toggling: true)
            return .handled
        }
        .overlay {
            if loaded?.directory != directory {
                ProgressView().controlSize(.small).accessibilityLabel("正在读取目录").allowsHitTesting(false)
            } else if let loadError {
                VStack(spacing: 8) {
                    Image(systemName: "folder.badge.questionmark").font(.title2).foregroundStyle(.secondary)
                    Text("无法打开目录").font(.headline)
                    Text(loadError).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if model.reconnectTarget(for: directory) != nil {
                        reconnectButton
                    } else {
                        Button("重试") { model.refresh() }
                        if directory.pathComponents.starts(with: ["/", "Volumes"]) {
                            Button("连接服务器…") { model.showsServerConnection = true }.disabled(model.isConnecting)
                        }
                    }
                }
                .padding(14)
            } else if displayed.isEmpty {
                Text(filter.isEmpty ? "空文件夹" : "没有匹配项").foregroundStyle(.secondary).allowsHitTesting(false)
            }
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: ExternalFiles.dropTypes.map(\.rawValue), isTargeted: $dropTargeted, perform: receiveDroppedFiles)
        .overlay {
            PromiseDropTarget(accept: { sender in
                guard !model.isWorking, loaded?.directory == directory, loadError == nil,
                      model.zoomedPane == nil || model.zoomedPane == index else { return false }
                return ExternalFiles.receiveDrag(sender, into: directory, model: model)
            }, targeted: $dropTargeted, enabled: model.zoomedPane == nil || model.zoomedPane == index)
        }
    }

    @discardableResult
    private func receiveDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty, !model.isWorking, loaded?.directory == directory, loadError == nil else { return false }
        let destination = directory
        let dragBoard = NSPasteboard(name: .drag)
        if ExternalFiles.receivePromises(dragBoard, into: destination, model: model) { return true }
        let origin = springDrag == NSPasteboard(name: .drag).changeCount ? springSource : nil
        let option = NSEvent.modifierFlags.contains(.option)
        springSource = nil
        springDrag = nil
        let direct = ExternalFiles.urls(dragBoard)
        if !direct.isEmpty {
            let files = direct.filter { $0.deletingLastPathComponent().standardizedFileURL.path != destination.standardizedFileURL.path }
            let move = !option && origin != nil && files.allSatisfy { $0.deletingLastPathComponent().path == origin?.path }
            model.perform(move ? .move(destination) : .copy(destination), on: files)
            return true
        }
        let readers = providers.map { provider in
            AsyncStream<URL?> { result in
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    result.yield(url)
                    result.finish()
                }
            }
        }
        Task { @MainActor in
            var sources = Set<URL>()
            for reader in readers {
                for await url in reader {
                    if let url, url.isFileURL, url.deletingLastPathComponent().path != destination.path {
                        sources.insert(url)
                    }
                }
            }
            if sources.isEmpty {
                model.operationError = "未收到可导入的文件，请确认来源应用支持文件拖放。"
            } else if model.isWorking {
                model.operationError = "当前窗口正在处理文件，请稍后再复制。"
            } else {
                let move = !option && origin != nil && sources.allSatisfy { $0.deletingLastPathComponent().path == origin?.path }
                model.perform(move ? .move(destination) : .copy(destination), on: Array(sources))
            }
        }
        return true
    }

    private func pasteFiles(forceMove: Bool = false, into folder: URL? = nil) {
        guard !model.isWorking else { model.operationError = "正在处理文件，请稍后粘贴。"; return }
        guard loaded?.directory == directory, loadError == nil else { model.operationError = "请等待当前目录加载完成后再粘贴。"; return }
        let directory = folder ?? self.directory
        let board = NSPasteboard.general
        let urls = ExternalFiles.urls(board)
        guard !urls.isEmpty else {
            if ExternalFiles.receivePromises(board, into: directory, model: model) { return }
            do {
                if try !ExternalFiles.saveContent(board, into: directory, model: model) {
                    model.operationError = "剪贴板中没有可粘贴的文件、图片或文字。"
                }
            } catch { model.operationError = error.localizedDescription }
            return
        }
        let cut = board.types?.contains(FileCut.marker) == true
        if cut || forceMove {
            let destination = directory.resolvingSymlinksInPath().standardizedFileURL.path
            let sources = urls.filter { $0.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path != destination }
            guard !sources.isEmpty else { return }
            let cleared = cut ? board.clearContents() : nil
            model.perform(.move(directory), on: sources) { remaining in
                if !remaining.isEmpty, let cleared, board.changeCount == cleared {
                    FileCut.write(Set(remaining))
                }
            }
        } else {
            model.perform(.copy(directory, duplicateInPlace: true), on: urls)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let recoveryMessage {
                Text(recoveryMessage).font(.caption).lineLimit(1).help(recoveryMessage)
            } else {
                Text(selectionSummary)
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if refreshing && loaded?.directory == directory { ProgressView().controlSize(.mini) }
            if let freeBytes {
                Text("可用 " + freeBytes.formatted(.byteCount(style: .file)))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            TextField("筛选名称", text: $filter)
                .font(.caption)
                .frame(maxWidth: 135)
                .focused($editingFilter)
                .onChange(of: editingFilter) { _, editing in if editing { model.selectPane(index) } }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
    }

    private var sortMenu: some View {
        Menu("排序方式") {
            Picker("排序依据", selection: Binding(get: { sort.field }, set: {
                changeSort(FileSort(field: $0, order: sort.order))
            })) {
                ForEach(FileSort.Field.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Divider()
            Picker("顺序", selection: Binding(get: { sort.order }, set: {
                changeSort(FileSort(field: sort.field, order: $0))
            })) {
                Text("升序").tag(SortOrder.forward)
                Text("降序").tag(SortOrder.reverse)
            }
        }
    }

    private var pasteItem: some View {
        Button("粘贴项目") { pasteFiles() }
            .disabled(model.isWorking || !ExternalFiles.canPaste(.general))
    }

    @ViewBuilder private func fileMenu(_ selected: Set<URL>) -> some View {
        if selected.isEmpty {
            Button("新建文件夹…", action: beginNewFolder).disabled(model.isWorking)
            pasteItem
            Divider()
            sortMenu
            Button("刷新") { model.refresh() }
        } else {
            let entry = selected.count == 1 ? entries.first { selected.contains($0.url) } : nil
            if let entry {
                Button("打开") { open(entry.url) }
                if entry.isFolder {
                    Button("粘贴到此文件夹") { pasteFiles(into: entry.url) }
                        .disabled(model.isWorking || !ExternalFiles.canPaste(.general))
                    Button("在新标签页中打开") { model.addTab(in: index, directory: entry.url) }
                } else {
                    Menu("打开方式") {
                        ForEach(NSWorkspace.shared.urlsForApplications(toOpen: entry.url), id: \.self) { app in
                            Button(FileManager.default.displayName(atPath: app.path)) {
                                NSWorkspace.shared.open([entry.url], withApplicationAt: app, configuration: .init()) { _, error in
                                    if let error { Task { @MainActor in model.operationError = error.localizedDescription } }
                                }
                            }
                        }
                    }
                }
                Divider()
            }
            Button("移到废纸篓…", role: .destructive) {
                deleteVolumeID = nil
                pendingTrash = Array(selected)
                confirmTrash = true
            }.disabled(model.isWorking)
            if let volume = model.networkVolumes.filter({ directory.standardizedFileURL.pathComponents.starts(with: $0.url.pathComponents) })
                .max(by: { $0.url.pathComponents.count < $1.url.pathComponents.count }), let id = volume.mountID {
                Button("永久删除…", role: .destructive) {
                    deleteVolumeID = id
                    pendingTrash = Array(selected)
                    confirmTrash = true
                }.disabled(model.isWorking)
            }
            Divider()
            if let entry {
                Button("显示简介") { infoItem = entry }
                Button("重新命名…") { rename(entry.url) }.disabled(model.isWorking)
                Button("快速查看") { quickLook.show(.init(pane: index, url: entry.url)) }
            }
            Button(selected.count == 1 ? "压缩“" + (entry?.name ?? selected.first!.lastPathComponent) + "”" : "压缩 \(selected.count) 个项目") {
                model.compress(selected, in: directory)
            }.disabled(model.isWorking)
            Button("制作副本") { model.perform(.copy(directory, duplicateInPlace: true), on: Array(selected)) }
                .disabled(model.isWorking)
            Divider()
            Button("拷贝") { FileCut.write(selected, cut: false) }
            Button("剪切") { FileCut.write(selected) }.disabled(model.isWorking)
            pasteItem
            Divider()
            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting(Array(selected)) }
            if model.workspace.layout.count > 1 {
                Menu("复制到其他栏") { transferButtons(selected, moving: false) }.disabled(model.isWorking)
                Menu("移动到其他栏") { transferButtons(selected, moving: true) }.disabled(model.isWorking)
            }
            Button("新建文件夹…", action: beginNewFolder).disabled(model.isWorking)
        }
    }

    @ViewBuilder private func transferButtons(_ selected: Set<URL>, moving: Bool) -> some View {
        ForEach(0..<model.workspace.layout.count, id: \.self) { target in
            if target != index {
                let destination = model.workspace.panes[target].tab.directory
                Button("第 \(target + 1) 栏 · \(destination.path)") {
                    model.perform(moving ? .move(destination) : .copy(destination), on: Array(selected))
                }
                .disabled(destination.path == directory.path)
            }
        }
    }

    private func open(_ url: URL) {
        model.selectPane(index)
        if displayed.first(where: { $0.url == url })?.isFolder == true {
            model.navigate(to: url, in: index)
        } else if !NSWorkspace.shared.open(url) {
            model.operationError = "无法打开 \(url.lastPathComponent)。"
        }
    }

    private func beginEditingPath() {
        model.selectPane(index)
        path = directory.path
        showsPathEditor = true
    }

    private func openPath() {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            model.operationError = "请输入以 / 或 ~ 开头的目录路径。"
            return
        }
        model.navigate(to: URL(fileURLWithPath: expanded, isDirectory: true), in: index)
        path = model.workspace.panes[index].tab.directory.path
        editingPath = false
    }

    private func beginNewFolder() {
        model.selectPane(index)
        name = ""
        newFolderParent = directory
    }

    private func chooseFolder() {
        guard let window = NSApp.keyWindow else { return }
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.directoryURL = directory
        picker.beginSheetModal(for: window) { result in
            if result == .OK, let url = picker.url { model.navigate(to: url, in: index) }
        }
    }

    @ViewBuilder private var reconnectButton: some View {
        if let attempt = model.remount(for: directory, in: index) {
            Button("推出并重连…") { model.pendingRemount = attempt }.disabled(model.isConnecting)
        } else if let server = model.reconnectTarget(for: directory) {
            Button(model.isConnecting ? "正在连接…" : "重新连接服务器") {
                let destination = directory
                Task { await model.reconnect(server, in: index, returningTo: destination) }
            }.disabled(model.isConnecting)
        }
    }

    private func updatePreview() {
        guard isActive || listFocused, selection.count == 1, let url = selection.first else { return }
        quickLook.followSelection(.init(pane: index, url: url))
    }

    private func rename(_ url: URL) {
        guard let window = NSApp.keyWindow else { return }
        let filename = url.lastPathComponent
        let isFolder = displayed.first(where: { $0.url == url })?.isFolder == true
        let stem = isFolder ? filename : (filename as NSString).deletingPathExtension
        let field = NSTextField(string: filename)
        field.frame.size = NSSize(width: 320, height: 24)
        let alert = NSAlert()
        alert.messageText = "重命名"
        alert.accessoryView = field
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { model.rename(url, to: field.stringValue) }
        }
        alert.window.makeFirstResponder(field)
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: (stem as NSString).length)
    }

    private func load(_ key: ListingKey) async {
        let requestedSort = sort
        let remote = network || key.directory.path.hasPrefix("/Volumes/")
        let volume = model.networkVolumes.first { key.directory.pathComponents.starts(with: $0.url.pathComponents) }
        let mount = volume?.mountID?.base64EncodedString() ?? "disk"
        let cacheKey = ("\(mount):\(key.showsHidden):" + key.directory.path) as NSString
        refreshing = true
        if loaded?.directory != key.directory {
            freeBytes = nil
            if remote, let cached = FolderRefresh.cache.object(forKey: cacheKey) {
                entries = cached.entries.sorted(using: requestedSort)
                loadError = nil
                loaded = key
            }
        }
        let worker = Task.detached(priority: .userInitiated) {
            Result { try DirectoryBrowser.list(key.directory, showsHidden: key.showsHidden, sort: requestedSort) }
        }
        let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        guard !Task.isCancelled else { return }
        refreshing = false
        switch result {
        case .success(let entries):
            if remote {
                FolderRefresh.cache.setObject(.init(entries), forKey: cacheKey, cost: entries.count)
            }
            self.entries = sort == requestedSort ? entries : entries.sorted(using: sort)
            loadError = nil
            selection.formIntersection(entries.map(\.url))
        case .failure(let error):
            FolderRefresh.cache.removeObject(forKey: cacheKey)
            freeBytes = nil
            entries = []
            loadError = error.localizedDescription
            selection = []
        }
        loaded = key
        if loadError == nil {
            let space = await Task.detached(priority: .utility) {
                try? key.directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
            }.value
            if !Task.isCancelled { freeBytes = space.map(Int64.init) }
        }
    }

    private struct ListingKey: Hashable, Sendable {
        var directory: URL
        var showsHidden: Bool
        var revision: Int
        var recoveryRevision: Int
    }

}

// Use absolute component URLs so repeated folder names navigate to the correct ancestor.
private struct DirectoryBreadcrumb: View {
    let directory: URL
    let editPath: () -> Void
    let navigate: (URL) -> Void

    private var ancestors: [URL] {
        var result = [directory]
        var url = directory
        while url.path != "/" && !url.path.isEmpty {
            url = url.deletingLastPathComponent()
            result.append(url)
        }
        return result.reversed()
    }

    var body: some View {
        GeometryReader { bounds in
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(ancestors, id: \.self) { folder in
                            if folder.path != "/" {
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                            }
                            Button(folder.path == "/" ? "/" : folder.lastPathComponent) { navigate(folder) }
                                .fixedSize().id(folder).help(folder.path)
                        }
                        Color.clear
                            .frame(minWidth: 16, maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2, perform: editPath)
                            .help("双击编辑完整路径")
                    }
                    .frame(minWidth: bounds.size.width, minHeight: bounds.size.height, alignment: .leading)
                }
                .scrollIndicators(.hidden)
                .onChange(of: directory, initial: true) { _, url in proxy.scrollTo(url) }
            }
        }
        .frame(height: 24)
    }
}

// Keep selection, dragging and toolbar actions on the original mouse event.
private struct ClickObserver: NSViewRepresentable {
    var outside = false
    let onClick: () -> Void

    func makeNSView(context: Context) -> ClickView {
        let view = ClickView(frame: .zero)
        view.outside = outside
        return view
    }

    func updateNSView(_ view: ClickView, context: Context) { view.onClick = onClick }

    static func dismantleNSView(_ view: ClickView, coordinator: ()) { view.stopObserving() }

    final class ClickView: NSView {
        var outside = false
        var onClick: (() -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopObserving()
            guard let window else { return }
            if outside {
                NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey),
                                                       name: NSWindow.didResignKeyNotification, object: window)
            }
            let clicks: NSEvent.EventTypeMask = outside ? [.leftMouseDown, .rightMouseDown] : .leftMouseDown
            monitor = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, let window = self.window, event.window === window, window.attachedSheet == nil else { return }
                    let inside = self.visibleRect.contains(self.convert(event.locationInWindow, from: nil))
                    if inside != self.outside {
                        Task { [weak self] in self?.onClick?() }
                    }
                }
                return event
            }
        }

        @objc private func windowResignedKey() { onClick?() }

        func stopObserving() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        }
    }
}
