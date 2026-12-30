import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum ExternalFiles {
    static let filenames = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    static let legacyPromise = NSPasteboard.PasteboardType("Apple files promise pasteboard type")
    static let promises = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) } + [legacyPromise]
    static let dropTypes = [NSPasteboard.PasteboardType.fileURL, filenames] + promises

    static func urls(_ board: NSPasteboard) -> [URL] {
        let objects = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ?? []
        let files = objects.compactMap { ($0 as? NSURL) as URL? }.filter(\.isFileURL)
        if !files.isEmpty { return files }
        if let paths = board.propertyList(forType: filenames) as? [String], !paths.isEmpty {
            return paths.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0) }
        }
        guard let text = board.string(forType: .string), text.utf8.count < 65536 else { return [] }
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        var result: [URL] = []
        for line in lines {
            let file: URL
            if line.hasPrefix("file://"), let url = URL(string: line), url.isFileURL,
               ["", "localhost"].contains(url.host ?? "") { file = url }
            else if line.hasPrefix("/") || line.hasPrefix("~/") {
                file = URL(fileURLWithPath: (line as NSString).expandingTildeInPath)
            } else { return [] }
            guard file.standardizedFileURL.path != "/", FileManager.default.fileExists(atPath: file.path) else { return [] }
            result.append(file)
        }
        return result
    }

    static func canPaste(_ board: NSPasteboard) -> Bool {
        board.availableType(from: dropTypes + [.png, .tiff, .string]) != nil ||
        board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    static func saveContent(_ board: NSPasteboard, into folder: URL, model: WorkspaceController) throws -> Bool {
        let data: Data
        let name: String
        if let png = board.data(forType: .png) {
            data = png
            name = "剪贴板图片.png"
        } else if let tiff = board.data(forType: .tiff),
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            data = png
            name = "剪贴板图片.png"
        } else if let text = board.string(forType: .string), !text.isEmpty {
            data = Data(text.utf8)
            name = "剪贴板文本.txt"
        } else { return false }
        let stage = try ImportStaging()
        let item = stage.url.appendingPathComponent(name)
        Task {
            do {
                try await Task.detached { try data.write(to: item, options: .withoutOverwriting) }.value
                await stage.deliver(item, into: folder, model: model)
            } catch { model.operationError = error.localizedDescription }
        }
        return true
    }

    static func receiveDrag(_ sender: NSDraggingInfo, into folder: URL, model: WorkspaceController) -> Bool {
        let board = sender.draggingPasteboard
        // Older archive utilities only write during the original dragging session.
        if board.availableType(from: [legacyPromise]) != nil,
           board.availableType(from: [.init("com.apple.NSFilePromiseItemMetaData")]) == nil {
            // Legacy senders may return no names and finish asynchronously.
            // They own extraction and any collision prompts in this directory.
            _ = sender.namesOfPromisedFilesDropped(atDestination: folder)
            model.refresh()
            return true
        }
        if receivePromises(board, into: folder, model: model) { return true }
        let files = urls(board)
        guard !files.isEmpty else { return false }
        model.perform(.copy(folder), on: files)
        return true
    }

    static func receivePromises(_ board: NSPasteboard, into folder: URL, model: WorkspaceController) -> Bool {
        guard board.availableType(from: promises) != nil,
              let receivers = board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
              !receivers.isEmpty else { return false }
        do {
            let stage = try ImportStaging()
            for receiver in receivers {
                receiver.receivePromisedFiles(atDestination: stage.url, options: [:], operationQueue: stage.queue) { [receiver] url, error in
                    withExtendedLifetime(receiver) {}
                    let message = error?.localizedDescription
                    Task { @MainActor in
                        if let message { model.operationError = message; return }
                        await stage.deliver(url, into: folder, model: model)
                    }
                }
            }
        } catch { model.operationError = error.localizedDescription }
        return true
    }
}

// A drag may supply several files asynchronously. Keep the private staging
// directory alive through the final callback and the final conflict dialog.
final class ImportStaging: Sendable {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("PaneDesk-Import-" + UUID().uuidString, isDirectory: true)
    let queue = OperationQueue()
    init() throws {
        queue.maxConcurrentOperationCount = 1
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    deinit {
        let directory = url
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: directory) }
    }

    @MainActor func deliver(_ item: URL, into folder: URL, model: WorkspaceController) async {
        guard item.isFileURL, item.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path else {
            model.operationError = "来源应用未在指定目录生成文件。"
            return
        }
        while model.isWorking { try? await Task.sleep(for: .milliseconds(100)) }
        model.perform(.copy(folder), on: [item]) { [self] _ in withExtendedLifetime(self) {} }
    }
}

// Receive deferred files while AppKit still owns the original dragging session.
// Normal clicks and ordinary file URL drags stay with the SwiftUI table.
struct PromiseDropTarget: NSViewRepresentable {
    let accept: (NSDraggingInfo) -> Bool
    @Binding var targeted: Bool

    let enabled: Bool

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        view.accept = enabled ? accept : nil
        view.highlight = { targeted = $0 }
    }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.detach() }

    // One native receiver per window. Resolve the pane at drop time because
    // resizing, zooming and switching layouts can all change the hit area.
    final class Anchor: NSView {
        weak var target: Target?
        var accept: ((NSDraggingInfo) -> Bool)?
        var highlight: ((Bool) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let content = window?.contentView else { return }
            let receiver = content.subviews.compactMap { $0 as? Target }.first ?? Target()
            if receiver.superview == nil {
                receiver.frame = content.bounds
                receiver.autoresizingMask = [.width, .height]
                receiver.registerForDraggedTypes(ExternalFiles.promises)
                content.addSubview(receiver, positioned: .above, relativeTo: nil)
            }
            receiver.anchors.add(self)
            target = receiver
        }
        func detach() {
            target?.anchors.remove(self)
            if target?.anchors.allObjects.isEmpty == true { target?.removeFromSuperview() }
            target = nil
        }
    }

    final class Target: NSView {
        let anchors = NSHashTable<Anchor>.weakObjects()
        weak var active: Anchor?
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard frame.contains(point) else { return nil }
            switch NSApp.currentEvent?.type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .leftMouseUp, .rightMouseUp: return nil
            default: break
            }
            return NSPasteboard(name: .drag).availableType(from: ExternalFiles.promises) == nil ? nil : self
        }
        func destination(_ sender: NSDraggingInfo) -> Anchor? {
            guard window?.attachedSheet == nil, sender.draggingSourceOperationMask.contains(.copy),
                  sender.draggingPasteboard.availableType(from: ExternalFiles.promises) != nil else { return nil }
            return anchors.allObjects.first { anchor in
                let point = anchor.convert(sender.draggingLocation, from: nil)
                return anchor.accept != nil && !anchor.isHiddenOrHasHiddenAncestor &&
                    anchor.bounds.contains(point) && anchor.visibleRect.contains(point)
            }
        }
        func select(_ pane: Anchor?) {
            guard active !== pane else { return }
            active?.highlight?(false)
            active = pane
            active?.highlight?(true)
        }
        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            select(destination(sender))
            return active == nil ? [] : .copy
        }
        override func draggingExited(_ sender: NSDraggingInfo?) { select(nil) }
        override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { destination(sender) != nil }
        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            defer { select(nil) }
            return destination(sender)?.accept?(sender) ?? false
        }
    }
}
