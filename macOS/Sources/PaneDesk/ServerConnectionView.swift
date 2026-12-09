import SwiftUI

@MainActor
struct ServerConnectionView: View {
    @ObservedObject var model: WorkspaceController
    @StateObject private var discovery = LocalShareDiscovery()
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var remember = true
    @State private var asGuest = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label("连接服务器", systemImage: "network").font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 6) {
                TextField("服务器地址", text: $address, prompt: Text("smb://nas.local/共享"))
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .onSubmit(connect)
                    .disabled(model.isConnecting)
                if !model.session.servers.isEmpty {
                    Menu("选择已保存的服务器") {
                        ForEach(model.session.servers) { saved in
                            Button(saved.address.absoluteString) {
                                address = saved.address.absoluteString
                                asGuest = saved.asGuest
                            }
                        }
                    }
                    .disabled(model.isConnecting)
                }
                Text("SMB  smb://主机/共享 · WebDAV  https://主机/dav/")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 16) {
                Toggle("保存服务器地址", isOn: $remember)
                Toggle("以访客身份连接", isOn: $asGuest)
            }
            .disabled(model.isConnecting)
            Button {
                if discovery.isBrowsing { discovery.stop() } else { discovery.start() }
            } label: {
                Label(discovery.isBrowsing ? "停止查找" : "查找局域网 SMB 共享", systemImage: "bonjour")
            }
            .disabled(model.isConnecting)
            if discovery.isBrowsing || discovery.error != nil { discoveryResults }
            if let error {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                if model.isConnecting {
                    ProgressView().controlSize(.small)
                    Text("正在连接…").foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.isConnecting ? "取消连接" : "关闭", role: .cancel) {
                    if model.isConnecting { model.cancelConnection() } else { dismiss() }
                }
                Button("连接", action: connect)
                    .keyboardShortcut(.defaultAction)
                    .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isConnecting)
            }
        }
        .padding(22)
        .frame(width: 480)
        .interactiveDismissDisabled(model.isConnecting)
        .onDisappear { discovery.stop() }
        .onChange(of: address) { _, _ in error = nil }
        .onChange(of: discovery.resolvedAddress) { _, resolved in
            if let resolved { address = resolved }
        }
    }

    private var discoveryResults: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let message = discovery.error { Text(message).font(.caption).foregroundStyle(.secondary) }
            if !discovery.services.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(discovery.services, id: \.name) { service in
                            Button { discovery.resolve(service) } label: {
                                Label(service.name, systemImage: "server.rack")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.borderless)
                            .disabled(discovery.isResolving || model.isConnecting)
                        }
                    }
                }
                .frame(maxHeight: 130)
            } else if discovery.isBrowsing && discovery.error == nil {
                Text("正在查找。也可以直接输入服务器地址。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func connect() {
        guard !model.isConnecting else { return }
        do {
            let server = try ServerAddress(address)
            let saveAddress = remember
            let guest = asGuest
            error = nil
            Task {
                switch await model.connect(to: server, asGuest: guest, remember: saveAddress) {
                case .connected: dismiss()
                case .cancelled: break
                case .failed(let message):
                    if model.showsServerConnection { error = message } else { model.operationError = message }
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

@MainActor
private final class LocalShareDiscovery: NSObject, ObservableObject,
    @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    @Published private(set) var services: [NetService] = []
    @Published private(set) var isBrowsing = false
    @Published private(set) var error: String?
    @Published private(set) var resolvedAddress: String?
    @Published private(set) var isResolving = false

    private var browser: NetServiceBrowser?
    private var pending: NetService?

    func start() {
        error = nil
        isBrowsing = true
        let browser = NetServiceBrowser()
        self.browser = browser
        browser.delegate = self
        browser.searchForServices(ofType: "_smb._tcp.", inDomain: "local.")
    }

    func stop() {
        stopResolving()
        browser?.delegate = nil
        browser?.stop()
        browser = nil
        services = []
        error = nil
        isBrowsing = false
    }

    func resolve(_ service: NetService) {
        stopResolving()
        error = nil
        resolvedAddress = nil
        pending = service
        isResolving = true
        service.delegate = self
        service.resolve(withTimeout: 8)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard self.browser === browser, !services.contains(where: { $0.name == service.name }) else { return }
        services.append(service)
        services.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard self.browser === browser else { return }
        services.removeAll { $0.name == service.name }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        guard self.browser === browser else { return }
        stop()
        error = "无法查找局域网共享。可以检查系统设置中的本地网络权限，或手动输入地址。"
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard pending === sender else { return }
        if let host = sender.hostName, (1...65535).contains(sender.port) {
            var address = URLComponents()
            address.scheme = "smb"
            address.host = host.hasSuffix(".") ? String(host.dropLast()) : host
            if sender.port != 445 { address.port = sender.port }
            resolvedAddress = address.string
        } else {
            error = "无法获取这台设备的 SMB 地址。"
        }
        stopResolving()
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        guard pending === sender else { return }
        stopResolving()
        error = "无法获取这台设备的 SMB 地址。"
    }

    private func stopResolving() {
        pending?.delegate = nil
        pending?.stop()
        pending = nil
        isResolving = false
    }
}
