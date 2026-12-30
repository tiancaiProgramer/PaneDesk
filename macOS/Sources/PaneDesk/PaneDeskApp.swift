import AppKit
import SwiftUI

@main @MainActor
struct PaneDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private static let primaryWindowID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    private static var assignedPrimaryWindow = false

    var body: some Scene {
        WindowGroup("PaneDesk", id: "browser", for: UUID.self) { $id in
            let primary = id == Self.primaryWindowID
            BrowserWindow(store: primary ? .local() : .local(window: id)) { window, model in
                appDelegate.register(model, in: window)
                if primary {
                    Self.assignedPrimaryWindow = true
                    appDelegate.window = window
                }
            }
        } defaultValue: {
            if Self.assignedPrimaryWindow { return UUID() }
            Self.assignedPrimaryWindow = true
            return Self.primaryWindowID
        }
        .defaultSize(width: BrowserFrame.initialSize.width, height: BrowserFrame.initialSize.height)
        .commands { BrowserCommands() }

    }
}

@MainActor
private struct BrowserWindow: View {
    @StateObject private var model: WorkspaceController
    @State private var quickLook = FileQuickLook()
    let onFind: (NSWindow, WorkspaceController) -> Void

    init(store: WorkspaceStore, onFind: @escaping (NSWindow, WorkspaceController) -> Void) {
        _model = StateObject(wrappedValue: WorkspaceController(store: store))
        self.onFind = onFind
    }

    var body: some View {
        WorkspaceView(model: model, quickLook: quickLook)
            .frame(minWidth: 950, minHeight: 520)
            .focusedSceneObject(model)
            .background(WindowReference { window in
                onFind(window, model)
                quickLook.attach(to: window)
            }.allowsHitTesting(false))
            .onReceive(NotificationCenter.default.publisher(for: WorkspaceController.filesChanged)) { event in
                if event.object as? WorkspaceController !== model { model.refresh() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refresh()
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
                refresh()
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
                refresh()
            }
            .task {
                model.refreshMountedLocations()
                // Let the workspace draw before creating the hidden system panel.
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                quickLook.preparePanel()
            }
    }

    private func refresh() {
        model.refreshMountedLocations()
        model.refresh()
    }
}

@MainActor
private struct BrowserCommands: Commands {
    @ObservedObject private var updater = UpdateController.shared
    @AppStorage("PaneDesk.checkUpdates") private var automaticUpdates = true
    @FocusedObject private var model: WorkspaceController?
    @AppStorage(AutomaticReconnect.preference) private var autoReconnect = true

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button(updater.checking ? "正在检查或下载更新…" : "检查更新…") {
                Task { await updater.check(manual: true) }
            }.disabled(updater.checking)
            Toggle("自动检查 GitHub 更新", isOn: $automaticUpdates)
        }
        CommandGroup(after: .newItem) {
            Button("新建文件夹…") {
                if let model { model.newFolderRequested.send(model.workspace.active) }
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(model.map { $0.isWorking || $0.searchScope != nil || $0.showsServerConnection } ?? true)
            Button("新建标签") {
                if let model { model.addTab(in: model.workspace.active) }
            }
            .keyboardShortcut("t", modifiers: .command)
            .disabled(model == nil)
            Button("关闭标签") {
                guard let model else { return }
                let active = model.workspace.active
                model.closeTab(model.workspace.panes[active].selected, in: active)
            }
            .keyboardShortcut("w", modifiers: [.command, .shift])
            .disabled(model.map { $0.workspace.panes[$0.workspace.active].tabs.count <= 1 } ?? true)
            Divider()
            Button("连接服务器…") { model?.showsServerConnection = true }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(model.map { $0.isConnecting || $0.searchScope != nil } ?? true)
        }
        CommandGroup(after: .pasteboard) {
            Button("将文件移动到当前栏") {
                if let model, NSApp.keyWindow?.firstResponder is NSTableView {
                    model.movePasteRequested.send(model.workspace.active)
                }
            }
                .keyboardShortcut("v", modifiers: [.command, .option])
                .disabled(model == nil || model?.isWorking == true)
        }
        CommandMenu("文件栏") {
            Toggle("自动重连网络目录", isOn: $autoReconnect)
            Button("搜索文件…") { model?.openSearch() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(model.map { $0.searchScope != nil || $0.showsServerConnection } ?? true)
            Divider()
            Button("后退") {
                if let model { model.go(true, in: model.workspace.active) }
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(model.map { !$0.canGo(true, in: $0.workspace.active) } ?? true)
            Button("前进") {
                if let model { model.go(false, in: model.workspace.active) }
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(model.map { !$0.canGo(false, in: $0.workspace.active) } ?? true)
            Divider()
            Button("刷新") {
                model?.refresh()
                model?.refreshMountedLocations()
            }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model == nil)
            Button(model?.workspace.showsHidden == true ? "隐藏隐藏文件" : "显示隐藏文件") { model?.toggleHidden() }
                .keyboardShortcut(".", modifiers: [.command, .shift])
                .disabled(model == nil)
            Button(model?.workspace.sidebarHidden == true ? "显示侧栏" : "隐藏侧栏") { model?.toggleSidebar() }
                .keyboardShortcut("s", modifiers: [.option, .command])
                .disabled(model == nil)
            Button("切换到下一栏") { model?.cyclePane() }
            .keyboardShortcut(.tab, modifiers: .option)
            .disabled(model.map { $0.workspace.layout.count == 1 } ?? true)
        }
    }
}

@MainActor
private enum BrowserFrame {
    private static let key = "PaneDesk.lastBrowserFrame"

    static var saved: NSRect? {
        guard let value = UserDefaults.standard.string(forKey: key) else { return nil }
        let rect = NSRectFromString(value)
        return rect.width >= 950 && rect.height >= 520 ? rect : nil
    }

    static var initialSize: CGSize { saved?.size ?? CGSize(width: 1180, height: 720) }

    static func save(_ window: NSWindow) {
        guard !window.styleMask.contains(.fullScreen), !window.isMiniaturized,
              window.frame.width >= 950, window.frame.height >= 520 else { return }
        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: key)
    }

    static func restore(_ window: NSWindow) {
        guard var rect = saved, !window.styleMask.contains(.fullScreen), !window.inLiveResize,
              let screen = NSScreen.screens.first(where: { $0.visibleFrame.contains(NSPoint(x: rect.midX, y: rect.midY)) })
                ?? window.screen ?? NSScreen.main else { return }
        let bounds = screen.visibleFrame
        rect.size.width = min(rect.width, bounds.width)
        rect.size.height = min(rect.height, bounds.height)
        rect.origin.x = min(max(rect.minX, bounds.minX), bounds.maxX - rect.width)
        rect.origin.y = min(max(rect.minY, bounds.minY), bounds.maxY - rect.height)
        if window.frame != rect { window.setFrame(rect, display: true) }
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    weak var window: NSWindow?
    private let workspaces = NSMapTable<NSWindow, WorkspaceController>.weakToWeakObjects()
    private var keyboardMonitor: Any?
    private let browsers = NSHashTable<NSWindow>.weakObjects()

    @objc private func saveBrowserFrame(_ notification: Notification) {
        guard let browser = notification.object as? NSWindow, browsers.contains(browser) else { return }
        BrowserFrame.save(browser)
    }

    @objc private func restoreBrowserFrame(_ notification: Notification) {
        guard let browser = notification.object as? NSWindow else { return }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: browser)
        restoreAfterLayout(browser)
    }

    private func restoreAfterLayout(_ browser: NSWindow) {
        // WindowGroup applies its scene size during presentation.
        DispatchQueue.main.async { [weak browser] in
            guard let browser, browser.isVisible else { return }
            BrowserFrame.restore(browser)
        }
    }

    func register(_ model: WorkspaceController, in window: NSWindow) {
        guard workspaces.object(forKey: window) !== model else { return }
        let anotherOpen = NSApp.windows.contains {
            $0 !== window && ($0.isVisible || $0.isMiniaturized) && workspaces.object(forKey: $0) != nil
        }
        browsers.add(window)
        workspaces.setObject(model, forKey: window)
        if !anotherOpen {
            if window.isKeyWindow {
                restoreAfterLayout(window)
            } else {
                NotificationCenter.default.addObserver(self, selector: #selector(restoreBrowserFrame),
                                                       name: NSWindow.didBecomeKeyNotification, object: window)
            }
        }
        model.chooseConflict = { [weak window] conflict in
            guard let window, window.isVisible else { return .stop }
            let alert = NSAlert()
            alert.messageText = "目标目录已有“" + conflict.target.lastPathComponent + "”"
            alert.informativeText = "来源：" + conflict.source.deletingLastPathComponent().path
                + "\n目标：" + conflict.target.deletingLastPathComponent().path
                + "\n\n保留两者会为传入的项目另取名称。"
            alert.addButton(withTitle: "保留两者")
            alert.addButton(withTitle: "跳过")
            alert.addButton(withTitle: "停止本次操作").keyEquivalent = "\u{1b}"
            if conflict.canReplace {
                alert.addButton(withTitle: "替换目标文件").hasDestructiveAction = true
            }
            alert.showsSuppressionButton = conflict.hasFollowingItems
            alert.suppressionButton?.title = "应用到本批次后续重名项目"
            let response = await alert.beginSheetModal(for: window)
            let all = alert.suppressionButton?.state == .on
            switch response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue {
            case 0: return all ? .applyToAll(.keepBoth) : .keepBoth
            case 1: return all ? .applyToAll(.skip) : .skip
            case 3 where conflict.canReplace: return all ? .applyToAll(.replace) : .replace
            default: return .stop
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["PaneDesk.checkUpdates": true])
        UpdateController.shared.busy = { [weak self] in
            self?.workspaces.objectEnumerator()?.allObjects.contains { ($0 as? WorkspaceController)?.isWorking == true } == true
        }
        Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                await UpdateController.shared.check(manual: false)
                try? await Task.sleep(for: .seconds(3600))
            }
        }
        for name in [NSWindow.willCloseNotification, NSWindow.didEndLiveResizeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(saveBrowserFrame), name: name, object: nil)
        }
        keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated {
                let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
                guard let window = event.window, window.isKeyWindow, window.attachedSheet == nil,
                      let model = self?.workspaces.object(forKey: window) else { return false }
                if model.searchScope == nil && !model.showsServerConnection {
                    let key = event.charactersIgnoringModifiers?.lowercased()
                    if modifiers == .command, let key, let number = Int(key), (1...4).contains(number) {
                        model.focusPane(number - 1)
                        return true
                    }
                    if modifiers == [.command, .shift], key == "t" {
                        if !event.isARepeat { model.reopenTab() }
                        return true
                    }
                    if modifiers == .command, key == "v",
                       !(window.firstResponder is NSText), !(window.firstResponder is NSTextField),
                       ExternalFiles.canPaste(.general) {
                        if !event.isARepeat { model.fileShortcut.send(9) }
                        return true
                    }
                    if modifiers == .command, key == "l" {
                        model.fileShortcut.send(37)
                        return true
                    }
                    if window.firstResponder is NSTableView,
                       (modifiers.isEmpty && [120, 98, 97, 101, 100].contains(event.keyCode)) || (modifiers == .command && key == "d") {
                        if !event.isARepeat && !model.isWorking { model.fileShortcut.send(modifiers == .command ? 2 : event.keyCode) }
                        return true
                    }
                }
                if modifiers == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "n" {
                    if !event.isARepeat, !model.isWorking { model.newFolderRequested.send(model.workspace.active) }
                    return true
                }
                if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "f" {
                    if !event.isARepeat { model.openSearch() }
                    return true
                }
                if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "c",
                   window.firstResponder is NSTableView, model.searchScope == nil {
                    if !event.isARepeat { model.copyRequested.send(model.workspace.active) }
                    return true
                }
                if modifiers == [.command, .option], event.charactersIgnoringModifiers?.lowercased() == "v",
                   window.firstResponder is NSTableView {
                    if !event.isARepeat { model.movePasteRequested.send(model.workspace.active) }
                    return true
                }
                // Let text fields, sheets and toolbar controls keep normal Tab traversal.
                guard event.keyCode == 48, modifiers.isEmpty || modifiers == .shift,
                      window.firstResponder is NSTableView, model.workspace.layout.count > 1 else { return false }
                if !event.isARepeat { model.cyclePane(backwards: modifiers == .shift) }
                return true
            }
            return handled ? nil : event
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let browser = NSApp.mainWindow, browsers.contains(browser) {
            BrowserFrame.save(browser)
        }
        if let keyboardMonitor { NSEvent.removeMonitor(keyboardMonitor) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag, let window, !window.isMiniaturized else { return true }
        window.makeKeyAndOrderFront(nil)
        restoreAfterLayout(window)
        return false
    }
}

private struct WindowReference: NSViewRepresentable {
    var onFind: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView { Reader(onFind: onFind) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Reader: NSView {
        let onFind: (NSWindow) -> Void

        init(onFind: @escaping (NSWindow) -> Void) {
            self.onFind = onFind
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onFind(window) }
        }
    }
}
