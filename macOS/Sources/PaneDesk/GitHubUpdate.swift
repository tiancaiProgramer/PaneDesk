import AppKit
import CryptoKit

struct GitHubUpdate {
    static let repository = "tiancaiProgramer/PaneDesk"
    static let releases = URL(string: "https://github.com/\(repository)/releases")!
    struct Release: Decodable {
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }
    struct Asset: Decodable {
        let name: String
        let digest: String?
        let browser_download_url: URL
        let size: Int
    }
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }
    let version: String
    let asset: Asset

    static func newest(_ releases: [Release], current: String) -> GitHubUpdate? {
        #if arch(arm64)
        let prefix = "PaneDesk-macOS-arm64-"
        #else
        let prefix = "PaneDesk-macOS-x86_64-"
        #endif
        var newest: GitHubUpdate?
        for release in releases where !release.draft && !release.prerelease {
            for asset in release.assets where asset.name.hasPrefix(prefix) && asset.name.hasSuffix(".zip") {
                let version = String(asset.name.dropFirst(prefix.count).dropLast(4))
                guard version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
                      version.compare(newest?.version ?? current, options: .numeric) == .orderedDescending,
                      asset.browser_download_url.absoluteString.hasPrefix(Self.releases.absoluteString + "/download/"),
                      asset.browser_download_url.lastPathComponent == asset.name else { continue }
                newest = GitHubUpdate(version: version, asset: asset)
            }
        }
        return newest
    }

    static func check() async throws -> GitHubUpdate? {
        let url = URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=30")!
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 20))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("暂时无法读取 GitHub 版本列表。") }
        let releases = try JSONDecoder().decode([Release].self, from: data)
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.3.0"
        return newest(releases, current: current)
    }

    func prepare(in folder: URL) async throws -> URL {
        guard let digest = asset.digest, digest.hasPrefix("sha256:"), (1...200_000_000).contains(asset.size) else {
            throw Failure("发布包缺少有效的 SHA-256 校验信息。")
        }
        let (archive, response) = try await URLSession.shared.download(from: asset.browser_download_url)
        defer { try? FileManager.default.removeItem(at: archive) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("下载失败，请稍后重试。") }
        return try unpack(archive, digest: digest, into: folder)
    }

    func unpack(_ archive: URL, digest: String, into folder: URL) throws -> URL {
        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard data.count == asset.size, digest == "sha256:" + hash else { throw Failure("安装包校验失败。") }
        func run(_ executable: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw Failure("安装包解压或签名验证失败。") }
        }
        try run("/usr/bin/ditto", ["-x", "-k", archive.path, folder.path])
        let app = folder.appendingPathComponent("PaneDesk.app", isDirectory: true)
        guard try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              let bundle = Bundle(url: app), bundle.bundleIdentifier == "local.panedesk.browser",
              bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version,
              bundle.executableURL?.lastPathComponent == "PaneDesk" else { throw Failure("应用标识或版本与发布信息不一致。") }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        return app
    }

    static func swap(_ app: URL, _ prepared: URL) throws {
        guard renamex_np(app.path, prepared.path, UInt32(RENAME_SWAP)) == 0 else {
            throw Failure("无法替换应用。请将 PaneDesk 放在可写的本机应用目录后重试。")
        }
    }
}

@MainActor
final class UpdateController: ObservableObject {
    static let shared = UpdateController()
    @Published private(set) var checking = false
    var busy: () -> Bool = { false }

    func check(manual: Bool) async {
        let settings = UserDefaults.standard
        guard !checking else { return }
        if !manual {
            guard settings.bool(forKey: "PaneDesk.checkUpdates"),
                  Date().timeIntervalSince1970 - settings.double(forKey: "PaneDesk.lastCheck") >= 86400 else { return }
        }
        checking = true
        defer { checking = false; installing = false }
        do {
            let update = try await GitHubUpdate.check()
            settings.set(Date().timeIntervalSince1970, forKey: "PaneDesk.lastCheck")
            guard let update else {
                if manual { message("当前已是最新版本") }
                return
            }
            guard manual || (NSApp.isActive && !busy() && NSApp.keyWindow?.attachedSheet == nil) else {
                settings.removeObject(forKey: "PaneDesk.lastCheck")
                return
            }
            let alert = NSAlert()
            alert.messageText = "发现 PaneDesk " + update.version
            alert.informativeText = "从 GitHub 下载并校验安装包，安装后自动重新打开应用。"
            alert.addButton(withTitle: "下载并更新")
            alert.addButton(withTitle: "稍后")
            alert.addButton(withTitle: "查看发布说明")
            let answer = alert.runModal()
            if answer == .alertThirdButtonReturn { NSWorkspace.shared.open(GitHubUpdate.releases) }
            guard answer == .alertFirstButtonReturn else { return }
            try await install(update)
        } catch {
            if manual || installing { message(error.localizedDescription) }
        }
    }

    private var installing = false
    private func install(_ update: GitHubUpdate) async throws {
        installing = true
        let app = Bundle.main.bundleURL
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                  appropriateFor: app, create: true)
        var cleanup = true
        defer { if cleanup { try? FileManager.default.removeItem(at: folder) } }
        let prepared = try await update.prepare(in: folder)
        guard !busy(), NSApp.windows.allSatisfy({ $0.attachedSheet == nil }) else {
            throw GitHubUpdate.Failure("请等文件操作完成并关闭对话框后再更新。")
        }
        try GitHubUpdate.swap(app, prepared)
        cleanup = false
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
            try? FileManager.default.removeItem(at: folder)
            NSApp.terminate(nil)
        } catch {
            try GitHubUpdate.swap(app, prepared)
            cleanup = true
            throw error
        }
    }

    private func message(_ text: String) {
        let alert = NSAlert()
        alert.messageText = text
        alert.runModal()
    }
}
