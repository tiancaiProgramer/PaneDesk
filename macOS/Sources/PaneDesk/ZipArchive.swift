import Foundation

enum ZipArchive {
    @discardableResult
    static func create(from selection: Set<URL>, in directory: URL) throws -> URL {
        let folder = directory.standardizedFileURL
        guard !selection.isEmpty, selection.allSatisfy({
            $0.isFileURL && $0.deletingLastPathComponent().standardizedFileURL.path == folder.path
        }) else { throw CocoaError(.fileReadInvalidFileName) }

        let fm = FileManager.default
        let stage = folder.appendingPathComponent(".panedesk-zip-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let archive = stage.appendingPathComponent("archive.zip")
        let manifest = stage.appendingPathComponent("items")
        var names = Data()
        for name in selection.map(\.lastPathComponent).sorted() {
            names.append(contentsOf: ("./" + name).utf8)
            names.append(0)
        }
        try names.write(to: manifest)

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        task.currentDirectoryURL = folder
        task.arguments = ["-c", "--format", "zip", "-f", archive.path, "--null", "-T", manifest.path]
        // libarchive uses the current locale to mark non-ASCII ZIP names as UTF-8.
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "en_US.UTF-8"
        task.environment = environment
        let diagnostics = Pipe()
        task.standardError = diagnostics
        try task.run()
        let output = diagnostics.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            let detail = String(decoding: output.prefix(2048), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(domain: "PaneDesk.ZipArchive", code: Int(task.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: detail.isEmpty ? "无法创建压缩文件。" : "无法创建压缩文件。\n" + detail])
        }

        let base = selection.count == 1 ? selection.first!.lastPathComponent : "归档"
        var number = 1
        while true {
            let suffix = number == 1 ? ".zip" : " \(number).zip"
            var stem = base
            while stem.utf8.count + suffix.utf8.count > 255 { stem.removeLast() }
            let destination = folder.appendingPathComponent(stem + suffix)
            do {
                try fm.moveItem(at: archive, to: destination)
                return destination
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                number += 1
            }
        }
    }
}
