import Combine
import Foundation

/// Browsers and resolvers run on the main run loop and live only for one user request.
@MainActor
final class MacDiscovery: NSObject, ObservableObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    struct Result: Identifiable {
        var id: String { host }
        let name: String
        let host: String
        let serviceSummary: String
    }

    private enum Kind: String, CaseIterable {
        case files = "_smb._tcp.", login = "_ssh._tcp.", screen = "_rfb._tcp."

        var port: Int {
            switch self { case .files: 445; case .login: 22; case .screen: 5900 }
        }

        var title: String {
            switch self { case .files: "文件共享"; case .login: "远程登录"; case .screen: "屏幕共享" }
        }
    }

    private struct Instance: Hashable {
        let kind: Kind
        let name: String

        init?(_ service: NetService) {
            guard service.domain.lowercased() == "local.", let kind = Kind(rawValue: service.type.lowercased()) else { return nil }
            self.kind = kind
            name = service.name
        }

        var displayName: String? {
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, trimmed.utf8.count <= 63,
                  trimmed.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                  !trimmed.contains(where: { #"/\@"#.contains($0) }) else { return nil }
            return trimmed
        }
    }

    @Published private(set) var searching = false
    @Published private(set) var results: [Result] = []
    @Published private(set) var message: String?

    private let makeBrowser: () -> NetServiceBrowser
    private let duration: Duration
    private var deadline: Task<Void, Never>?
    private var localHost: String?
    private var browsers: [Kind: NetServiceBrowser] = [:]
    private var pending: [NetService] = []
    private var resolving: [Instance: NetService] = [:]
    private var hosts: [Instance: String] = [:]
    private var accepted = 0

    init(duration: Duration = .seconds(12), makeBrowser: @escaping () -> NetServiceBrowser = NetServiceBrowser.init) {
        self.duration = duration
        self.makeBrowser = makeBrowser
    }

    func start(localHost: String?) {
        stop()
        self.localHost = localHost.flatMap(MacLinkAddress.normalizedHost)
        searching = true
        deadline = Task { [weak self, duration] in
            try? await Task.sleep(for: duration)
            if !Task.isCancelled { self?.finish() }
        }
        for kind in Kind.allCases { browsers[kind] = makeBrowser() }
        for (kind, browser) in browsers {
            browser.delegate = self
            browser.searchForServices(ofType: kind.rawValue, inDomain: "local.")
        }
    }

    func stop() {
        finish()
        results = []
        message = nil
    }

    isolated deinit { cancelSearch() }

    private func cancelSearch() {
        deadline?.cancel()
        deadline = nil
        for browser in browsers.values { browser.delegate = nil; browser.stop() }
        for service in resolving.values { service.delegate = nil; service.stop() }
        browsers.removeAll()
        resolving.removeAll()
        pending.removeAll()
        hosts.removeAll()
        accepted = 0
    }

    private func finish() {
        guard searching else { return }
        cancelSearch()
        searching = false
        if results.isEmpty, message == nil {
            message = "未发现可用的共享服务。请检查对方共享设置和本地网络权限，或手动输入地址。"
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        guard let kind = browsers.first(where: { $0.value === browser })?.key else { return }
        browsers[kind] = nil
        browser.delegate = nil
        browser.stop()
        message = "部分服务查找失败。请检查「系统设置 → 隐私与安全性 → 本地网络」，或手动输入地址。"
        if browsers.isEmpty { finish() }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard accepted < 64, let key = Instance(service), browsers[key.kind] === browser,
              hosts[key] == nil, resolving[key] == nil, !pending.contains(where: { Instance($0) == key }) else { return }
        accepted += 1
        pending.append(service)
        resolveNext()
    }

    private func resolveNext() {
        while resolving.count < 8, !pending.isEmpty {
            let service = pending.removeFirst()
            guard let key = Instance(service) else { continue }
            resolving[key] = service
            service.delegate = self
            service.resolve(withTimeout: 3)
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard let key = Instance(service), browsers[key.kind] === browser else { return }
        pending.removeAll { Instance($0) == key }
        if let active = resolving.removeValue(forKey: key) {
            active.delegate = nil
            active.stop()
            resolveNext()
        }
        if hosts.removeValue(forKey: key) != nil { updateResults() }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        resolved(sender, host: sender.hostName)
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolved(sender, host: nil)
    }

    private func resolved(_ service: NetService, host: String?) {
        guard let key = Instance(service), resolving[key] === service else { return }
        resolving[key] = nil
        if service.port == key.kind.port, let host = host.flatMap(MacLinkAddress.normalizedHost),
           host.hasSuffix(".local"), host != localHost {
            hosts[key] = host
            updateResults()
        }
        service.delegate = nil
        service.stop()
        resolveNext()
    }

    private func updateResults() {
        results = Dictionary(grouping: hosts, by: { $0.value }).map { host, entries in
            let instances = entries.map(\.key)
            let kinds = Kind.allCases.filter { kind in instances.contains { $0.kind == kind } }
            let name = instances.compactMap(\.displayName).min() ?? host
            return Result(name: name, host: host, serviceSummary: kinds.map(\.title).joined(separator: " · "))
        }.sorted { $0.host < $1.host }
    }
}
