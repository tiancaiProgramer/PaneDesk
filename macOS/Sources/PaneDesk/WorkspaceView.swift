import SwiftUI

@MainActor
struct WorkspaceView: View {
    @ObservedObject var model: WorkspaceController
    let quickLook: FileQuickLook
    @Environment(\.colorScheme) private var colorScheme
    @State private var naming = false
    @State private var workspaceName = ""
    @AppStorage(AutomaticReconnect.preference) private var autoReconnect = true
    @State private var serverMessages: [URL: String] = [:]

    private var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    private var active: Int { model.workspace.active }
    private var sidebarBackground: Color { Color(white: colorScheme == .dark ? 0.145 : 0.91) }

    var body: some View {
        if #available(macOS 15.0, *) {
            workspaceContent.allowsWindowActivationEvents()
        } else {
            workspaceContent
        }
    }

    private var workspaceContent: some View {
        VStack(spacing: 0) {
            if let message = model.storeError {
                Label(message, systemImage: "exclamationmark.triangle")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.orange.opacity(0.12))
            }
            HStack(spacing: 0) {
                if !model.workspace.sidebarHidden {
                    sidebar.frame(width: 190)
                    Divider()
                }
                panes.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onDisappear {
            if let control = model.transferStatus?.control, [.paused, .pausing].contains(control.state) {
                control.cancel()
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .background {
            if autoReconnect {
                ForEach(model.session.servers) { server in
                    Color.clear.task(id: server.asGuest) {
                        for await status in AutomaticReconnect.shared.observe(server) {
                            guard !Task.isCancelled else { return }
                            switch status {
                            case .available: serverMessages[server.address] = nil
                            case .message(let message): serverMessages[server.address] = message
                            }
                        }
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .toolbarBackground(Color(nsColor: .windowBackgroundColor), for: .windowToolbar)
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { model.toggleSidebar() } label: { Label("切换侧栏", systemImage: "sidebar.left") }
                    .help("显示或隐藏侧栏（⌥⌘S）")
                Picker("分栏布局", selection: Binding(
                    get: { model.workspace.layout }, set: { model.setLayout($0) }
                )) {
                    ForEach(PaneLayout.allCases) { layout in
                        Label(layout.title, systemImage: layout.icon).tag(layout)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .help("分栏布局")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if model.isWorking && model.transferStatus == nil { ProgressView().controlSize(.small).help("正在处理文件") }
                if model.isConnecting {
                    ProgressView().controlSize(.small).help("正在连接服务器")
                    Button { model.cancelConnection() } label: { Label("取消连接", systemImage: "xmark.circle") }
                }
                if let transfer = model.transferStatus {
                    TransferButton(transfer: transfer)
                }
                Button { model.openSearch() } label: { Label("搜索文件", systemImage: "magnifyingglass") }
                Button {
                    model.refresh()
                    model.refreshMountedLocations()
                } label: { Label("刷新", systemImage: "arrow.clockwise") }
                Button { model.addTab(in: active) } label: { Label("新建标签", systemImage: "plus") }
                Button { beginNaming() } label: { Label("保存工作区", systemImage: "square.and.arrow.down") }
            }
        }
        .sheet(isPresented: $model.showsServerConnection) { ServerConnectionView(model: model) }
        .sheet(item: $model.searchScope) { scope in
            FileSearchView(scope: scope) { directory in
                model.navigate(to: directory, in: scope.pane)
            }
        }
        .alert("保存工作区", isPresented: $naming) {
            TextField("名称", text: $workspaceName)
            Button("保存") { model.saveWorkspace(named: workspaceName) }
            Button("取消", role: .cancel) {}
        }
        .alert("推出共享卷并重新连接？", isPresented: Binding(
            get: { model.pendingRemount != nil }, set: { if !$0 { model.pendingRemount = nil } }
        ), presenting: model.pendingRemount) { attempt in
            Button("推出并重连") {
                Task { await model.reconnect(attempt.server, in: attempt.pane, returningTo: attempt.directory,
                                             replacing: attempt.volume) }
            }
            Button("取消", role: .cancel) {}
        } message: { attempt in
            Text("将从这台 Mac 推出「\(attempt.volume.name)」，再重新连接。请先关闭正在使用该共享卷的文件。")
        }
        .alert("操作未完成", isPresented: Binding(
            get: { model.operationError != nil }, set: { if !$0 { model.operationError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.operationError ?? "")
        }
        .alert("服务器连接失败", isPresented: Binding(
            get: { model.reconnectFailure != nil }, set: { if !$0 { model.reconnectFailure = nil } }
        ), presenting: model.reconnectFailure) { failure in
            Button(failure.replacing == nil ? "重试连接" : "重试推出并重连") {
                Task { await model.reconnect(failure.server, in: failure.pane, returningTo: failure.directory,
                                             replacing: failure.replacing) }
            }
            Button("关闭", role: .cancel) {}
        } message: { failure in
            Text(failure.message)
        }
    }

    @ViewBuilder private var panes: some View {
        switch model.workspace.layout {
        case .single:
            pane(0)
        case .columns:
            HSplitView { pane(0); pane(1) }
        case .rows:
            VSplitView { pane(0); pane(1) }
        case .three:
            HSplitView { pane(0); pane(1); pane(2) }
        case .grid:
            VSplitView {
                HSplitView { pane(0); pane(1) }
                HSplitView { pane(2); pane(3) }
            }
        }
    }

    private func pane(_ index: Int) -> some View {
        FolderPane(model: model, quickLook: quickLook, index: index)
            .frame(minWidth: 240, maxWidth: .infinity, minHeight: 210, maxHeight: .infinity)
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                VStack(alignment: .leading, spacing: 3) {
                    sectionTitle("位置")
                    location("个人文件夹", icon: "house", url: home)
                    location("桌面", icon: "desktopcomputer", url: home.appendingPathComponent("Desktop"))
                    location("文稿", icon: "doc", url: home.appendingPathComponent("Documents"))
                    location("下载", icon: "arrow.down.circle", url: home.appendingPathComponent("Downloads"))
                    location("影片", icon: "film", url: home.appendingPathComponent("Movies"))
                    location("音乐", icon: "music.note", url: home.appendingPathComponent("Music"))
                    location("图片", icon: "photo", url: home.appendingPathComponent("Pictures"))
                    location("应用程序", icon: "square.grid.2x2", url: URL(fileURLWithPath: "/Applications"))
                }
                networkLocations
                VStack(alignment: .leading, spacing: 3) {
                    sectionTitle("磁盘")
                    ForEach(model.disks) { disk in
                        location(disk.name, icon: "internaldrive", url: disk.url).help(disk.url.path)
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        sectionTitle("收藏")
                        Spacer()
                        sidebarAction("收藏当前目录") { model.addBookmark(model.workspace.panes[active].tab.directory) }
                    }
                    ForEach(model.session.bookmarks, id: \.self) { url in
                        location(url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent, icon: "folder", url: url)
                            .contextMenu { Button("移除收藏") { model.removeBookmark(url) } }
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        sectionTitle("工作区")
                        Spacer()
                        sidebarAction("保存当前工作区", action: beginNaming)
                    }
                    ForEach(model.session.saved) { saved in
                        sidebarRow(saved.name, icon: saved.workspace.layout.icon) { model.restoreWorkspace(saved) }
                            .contextMenu { Button("移除工作区") { model.removeWorkspace(saved.id) } }
                    }
                }
            }
            .padding(13)
        }
        .background(sidebarBackground)
    }

    private var networkLocations: some View {
        let servers = model.session.servers
        let volumes = model.networkVolumes
        return VStack(alignment: .leading, spacing: 3) {
            sectionTitle("网络")
            sidebarRow("连接服务器…", icon: "network") { model.showsServerConnection = true }
                .disabled(model.isConnecting)
            ForEach(volumes) { volume in
                location(volume.name, icon: "externaldrive.connected.to.line.below", url: volume.url)
                    .help(volume.url.path)
                    .contextMenu {
                        if let attempt = model.remount(for: volume.url, in: active) {
                            Button("推出并重连…") { model.pendingRemount = attempt }.disabled(model.isConnecting)
                        }
                        if let endpoint = volume.endpoint,
                           let saved = servers.first(where: { NetworkEndpoint($0.address) == endpoint }) {
                            Button("移除服务器地址") { model.removeServer(saved.address) }
                        }
                    }
            }
            ForEach(NetworkShare.unmountedServers(servers, volumes: volumes)) { saved in
                if let server = try? ServerAddress(saved.address.absoluteString) {
                    sidebarRow(server.title, icon: "server.rack") {
                        Task { await model.reconnect(saved, in: active) }
                    }
                    .disabled(model.isConnecting)
                    .help(autoReconnect ? serverMessages[saved.address] ?? saved.address.absoluteString : saved.address.absoluteString)
                    .contextMenu { Button("移除服务器地址") { model.removeServer(saved.address) } }
                }
            }
        }
    }

    private func beginNaming() {
        workspaceName = ""
        naming = true
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 7)
    }

    private func sidebarAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "plus").font(.caption.weight(.semibold)) }
            .buttonStyle(.borderless).accessibilityLabel(title).help(title).padding(.trailing, 5)
    }

    private func location(_ title: String, icon: String, url: URL) -> some View {
        sidebarRow(title, icon: icon, selected: model.workspace.panes[active].tab.directory.path == url.path) {
            model.navigate(to: url, in: active)
        }
    }

    private func sidebarRow(_ title: String, icon: String, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 17)
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(selected ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct TransferButton: View {
    let transfer: WorkspaceController.TransferStatus
    @State private var expanded = false

    var body: some View {
        let remaining = transfer.count - transfer.index + 1
        Button { expanded.toggle() } label: {
            Text(remaining > 99 ? "99+" : String(remaining))
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(2)
                .frame(width: 24, height: 24)
                .background(Circle().fill(.secondary.opacity(expanded ? 0.20 : 0.10)))
                .overlay(Circle().strokeBorder(.secondary.opacity(0.45), lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("查看传输进度（剩余 \(remaining) 项）")
        .accessibilityLabel("传输，剩余 \(remaining) 项")
        .popover(isPresented: $expanded, arrowEdge: .bottom) {
            TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                details
            }
            .padding(14)
            .frame(width: 320)
        }
    }

    private var details: some View {
        let state = transfer.control.state
        let total = transfer.progress.totalUnitCount
        let done = min(transfer.progress.completedUnitCount, total)
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(transfer.moving ? "移动文件" : "复制文件").font(.headline)
                Spacer()
                Text("\(transfer.index) / \(transfer.count)").foregroundStyle(.secondary)
            }
            Text(transfer.file.lastPathComponent).lineLimit(1).truncationMode(.middle)
            if total > 0 {
                ProgressView(value: Double(done), total: Double(total))
                HStack {
                    Text(ByteCountFormatter.string(fromByteCount: done, countStyle: .file) + " / " +
                         ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
                    Spacer()
                    Text((Double(done) / Double(total)).formatted(.percent.precision(.fractionLength(0))))
                }.font(.caption).monospacedDigit()
            } else {
                ProgressView().controlSize(.small)
            }
            HStack {
                switch state {
                case .pausing: Text("等待暂停")
                case .paused: Text("已暂停")
                case .cancelled: Text("正在取消…")
                case .running: EmptyView()
                }
                Spacer()
                Button(state == .running ? "暂停" : "继续") { transfer.control.togglePause() }
                Button("取消") { transfer.control.cancel() }
            }.disabled(state == .cancelled)
        }
    }
}
