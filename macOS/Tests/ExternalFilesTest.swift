import AppKit
import UniformTypeIdentifiers

private final class FolderProvider: NSObject, NSFilePromiseProviderDelegate {
    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String { "解压文件夹" }
    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        print("writing",url.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("test".utf8).write(to: url.appendingPathComponent("test.txt"))
            completionHandler(nil)
        } catch { completionHandler(error) }
    }
}

@main @MainActor struct ExternalFilesTest {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try await runTest(); exit(0) }
            catch { print(error); exit(1) }
        }
        app.run()
    }
    static func runTest() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("源 文件夹", isDirectory: true)
        let dest = root.appendingPathComponent("目标", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        let file = source.appendingPathComponent("测试.txt")
        try Data("test".utf8).write(to: file)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = WorkspaceController(store: WorkspaceStore(url: root.appendingPathComponent("session"),home: root))
        board.writeObjects([source as NSURL,file as NSURL])
        precondition(ExternalFiles.canPaste(board))
        precondition(ExternalFiles.urls(board).map(\.path) == [source.path,file.path])
        model.perform(.copy(dest), on: ExternalFiles.urls(board))
        while model.isWorking { try await Task.sleep(for: .milliseconds(30)) }
        precondition(fm.fileExists(atPath: dest.appendingPathComponent("源 文件夹/测试.txt").path))
        precondition(fm.fileExists(atPath: dest.appendingPathComponent("测试.txt").path))
        precondition(fm.fileExists(atPath: file.path))
        board.clearContents()
        board.setPropertyList([source.path,file.path], forType: ExternalFiles.filenames)
        precondition(ExternalFiles.urls(board).map(\.path) == [source.path,file.path])
        print("PASS modern and legacy file lists, folder copy and source preservation")
        board.clearContents()
        board.setString(source.path + "\n" + file.absoluteString, forType: .string)
        precondition(ExternalFiles.urls(board).map(\.path) == [source.path,file.path])
        for (type,name) in [(NSPasteboard.PasteboardType.string,"剪贴板文本.txt"),(.png,"剪贴板图片.png")] {
            board.clearContents()
            let bytes = type == .string ? Data("剪贴板测试".utf8) : NSBitmapImageRep(data: NSImage(systemSymbolName: "folder", accessibilityDescription: nil)!.tiffRepresentation!)!.representation(using: .png,properties: [:])!
            board.setData(bytes, forType: type)
            let accepted = try ExternalFiles.saveContent(board, into: dest, model: model)
            precondition(accepted)
            let output = dest.appendingPathComponent(name)
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(30))
                if !model.isWorking && fm.fileExists(atPath: output.path) { break }
            }
            let saved = try Data(contentsOf: output)
            precondition(saved == bytes)
        }
        print("PASS path list, clipboard text and image")
        board.clearContents()
        let delegate = FolderProvider()
        let provider = NSFilePromiseProvider(fileType: UTType.folder.identifier, delegate: delegate)
        board.writeObjects([provider])
        precondition(board.availableType(from: ExternalFiles.promises) != nil)
        let stage = try ImportStaging()
        let item = stage.url.appendingPathComponent("解压文件夹", isDirectory: true)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            delegate.filePromiseProvider(provider, writePromiseTo: item) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
        await stage.deliver(item, into: dest, model: model)
        while model.isWorking { try await Task.sleep(for: .milliseconds(30)) }
        let content = try Data(contentsOf: dest.appendingPathComponent("解压文件夹/test.txt"))
        precondition(content == Data("test".utf8))
        print("PASS staged directory and nested content")
    }
}
