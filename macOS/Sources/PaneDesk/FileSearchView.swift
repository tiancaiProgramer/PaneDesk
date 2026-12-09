import AppKit
import SwiftUI

@MainActor
struct FileSearchView: View {
    let scope: WorkspaceController.SearchScope
    let navigate: (URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var matches: [DirectoryBrowser.SearchMatch] = []
    @State private var selection: URL?
    @State private var worker: Task<DirectoryBrowser.SearchSummary, Error>?
    @State private var searchID: UUID?
    @State private var status: Status = .idle

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("搜索文件").font(.title2.weight(.semibold))
            HStack(spacing: 8) {
                TextField("文件名或文件夹名", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                    .onSubmit(start)
                Button("搜索", action: start)
                    .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if worker != nil { Button("停止", action: stop) }
            }
            Label(scope.directory.path, systemImage: "folder")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help("搜索此目录与所有子目录\n\(scope.directory.path)")
            results
            HStack(spacing: 8) {
                if worker != nil { ProgressView().controlSize(.small) }
                Text(statusText).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                Button("打开所在文件夹") {
                    if let selection { openFolder(selection.deletingLastPathComponent()) }
                }
                .disabled(selection == nil)
                Button("关闭", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(minWidth: 660, minHeight: 420)
        .onAppear { searchFocused = true }
        .onDisappear(perform: stop)
    }

    private var results: some View {
        Table(of: DirectoryBrowser.SearchMatch.self, selection: $selection) {
            TableColumn("名称") { match in
                Label(match.name, systemImage: match.isFolder ? "folder" : "doc")
                    .lineLimit(1)
                    .help(match.url.path)
            }
            .width(min: 180, ideal: 250)
            TableColumn("所在文件夹") { match in
                let path = match.url.deletingLastPathComponent().path
                Text(path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(path)
            }
        } rows: {
            ForEach(matches) { match in
                TableRow(match).itemProvider { NSItemProvider(object: match.url as NSURL) }
            }
        }
        .contextMenu(forSelectionType: URL.self) { selected in
            if let match = match(for: selected) {
                Button("打开") { open(match) }
                Button("打开所在文件夹") { openFolder(match.url.deletingLastPathComponent()) }
                Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([match.url]) }
            }
        } primaryAction: { selected in
            if let match = match(for: selected) { open(match) }
        }
        .overlay {
            if matches.isEmpty {
                Group {
                    switch status {
                    case .idle: Text("输入名称，在当前目录及其子目录中搜索")
                    case .searching: Text("正在查找文件…")
                    case .done: Text("没有匹配的文件或文件夹")
                    case .stopped: Text("搜索已停止")
                    case .failed: Text("无法完成搜索")
                    }
                }
                .foregroundStyle(.secondary)
                .allowsHitTesting(false)
            }
        }
    }

    private var statusText: String {
        switch status {
        case .idle: return ""
        case .searching: return "已找到 \(matches.count) 项"
        case .stopped: return "已停止，保留 \(matches.count) 项"
        case .failed(let error): return error
        case .done(let summary):
            let count = summary.truncated
                ? "显示前 \(matches.count) 项，可缩小搜索范围或修改关键词"
                : "找到 \(matches.count) 项"
            return summary.skipped == 0 ? count : "\(count)，\(summary.skipped) 处无法读取"
        }
    }

    private func start() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        worker?.cancel()
        let id = UUID()
        searchID = id
        selection = nil
        matches = []
        status = .searching
        let root = scope.directory
        let showsHidden = scope.showsHidden
        let search = Task.detached(priority: .userInitiated) {
            try await DirectoryBrowser.search(in: root, matching: text, showsHidden: showsHidden) { batch in
                if searchID == id { matches.append(contentsOf: batch) }
            }
        }
        worker = search
        Task {
            let result = await search.result
            guard searchID == id else { return }
            searchID = nil
            worker = nil
            switch result {
            case .success(let summary): status = .done(summary)
            case .failure(let error): status = .failed(error.localizedDescription)
            }
        }
    }

    private func stop() {
        guard let worker else { return }
        worker.cancel()
        self.worker = nil
        searchID = nil
        status = .stopped
    }

    private func match(for selected: Set<URL>) -> DirectoryBrowser.SearchMatch? {
        guard let url = selected.first else { return nil }
        return matches.first { $0.url == url }
    }

    private func open(_ match: DirectoryBrowser.SearchMatch) {
        if match.isFolder {
            openFolder(match.url)
        } else if !NSWorkspace.shared.open(match.url) {
            status = .failed("无法打开 \(match.name)。")
        }
    }

    private func openFolder(_ directory: URL) {
        navigate(directory)
        dismiss()
    }

    private enum Status {
        case idle, searching, stopped, done(DirectoryBrowser.SearchSummary), failed(String)
    }
}
