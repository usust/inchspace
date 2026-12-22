//
//  LaunchpadOpenService.swift
//  inchspace
//

import AppKit
import Foundation

@MainActor
enum LaunchpadOpenService {
    /// 打开成功后的目标应用身份。
    struct OpenedDestination {
        let runningApplication: NSRunningApplication?
        let bundleIdentifier: String?

        var isCurrentApplication: Bool {
            if let runningApplication {
                return runningApplication.processIdentifier == ProcessInfo.processInfo.processIdentifier
            }
            guard let bundleIdentifier else { return false }
            return bundleIdentifier == Bundle.main.bundleIdentifier
        }
    }

    enum OpenError: LocalizedError {
        case applicationUnavailable
        case directoryUnavailable
        case invalidWebsite
        case openFailed(String)

        var errorDescription: String? {
            switch self {
            case .applicationUnavailable: "找不到这个应用，它可能已移动或卸载。"
            case .directoryUnavailable: "目录不存在或授权已失效，请重新选择该目录。"
            case .invalidWebsite: "请输入有效的 HTTP 或 HTTPS 地址，网址中不能包含空白字符。"
            case let .openFailed(message): "无法打开：\(message)"
            }
        }
    }

    static func open(_ item: LaunchItem) async throws -> OpenedDestination {
        switch item.target {
        case let .application(bundleIdentifier, path):
            let applicationURL = try resolveApplicationURL(
                bundleIdentifier: bundleIdentifier,
                path: path,
                bookmarkData: item.bookmarkData
            )
            let didStart = applicationURL.startAccessingSecurityScopedResource()
            defer {
                if didStart { applicationURL.stopAccessingSecurityScopedResource() }
            }
            let application = try await openApplication(at: applicationURL)
            return OpenedDestination(
                runningApplication: application,
                bundleIdentifier: application.bundleIdentifier ?? bundleIdentifier
            )

        case let .directory(path):
            let fallbackURL = URL(fileURLWithPath: path, isDirectory: true)
            let didOpen = try SecurityScopedBookmarkService.withAccess(
                to: item.bookmarkData,
                fallbackURL: fallbackURL
            ) { url in
                var directory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue else {
                    throw OpenError.directoryUnavailable
                }
                return NSWorkspace.shared.open(url)
            }
            guard didOpen else { throw OpenError.directoryUnavailable }
            return OpenedDestination(
                runningApplication: nil,
                bundleIdentifier: "com.apple.finder"
            )

        case let .website(rawURL):
            guard let url = normalizedWebsiteURL(from: rawURL) else {
                throw OpenError.invalidWebsite
            }
            let browserURL = NSWorkspace.shared.urlForApplication(toOpen: url)
            let browserBundleIdentifier = browserURL
                .flatMap(Bundle.init(url:))?
                .bundleIdentifier
            guard NSWorkspace.shared.open(url) else {
                throw OpenError.openFailed(url.host() ?? "网站")
            }
            return OpenedDestination(
                runningApplication: nil,
                bundleIdentifier: browserBundleIdentifier
            )
        }
    }

    static func revealInFinder(_ item: LaunchItem) throws {
        switch item.target {
        case let .application(bundleIdentifier, path):
            let fallbackURL = try resolveApplicationURL(
                bundleIdentifier: bundleIdentifier,
                path: path,
                bookmarkData: nil
            )
            try SecurityScopedBookmarkService.withAccess(to: item.bookmarkData, fallbackURL: fallbackURL) { url in
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        case let .directory(path):
            try SecurityScopedBookmarkService.withAccess(
                to: item.bookmarkData,
                fallbackURL: URL(fileURLWithPath: path, isDirectory: true)
            ) { url in
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        case .website:
            return
        }
    }

    nonisolated static func normalizedWebsiteURL(from input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else { return nil }
        let hasScheme = trimmed.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*://"#, options: .regularExpression) != nil
        let candidate = hasScheme ? trimmed : "https://\(trimmed)"
        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              components.user == nil, components.password == nil,
              let host = components.encodedHost, !host.isEmpty,
              !candidate.dropFirst(scheme.count + 3).prefix(while: { !"/?#".contains($0) }).hasSuffix(":"),
              (1...65535).contains(components.port ?? 443),
              let url = components.url else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &address) == 1 else { return nil }
        } else {
            // Validate the ASCII representation so internationalized domain names remain usable.
            let domain = host.hasSuffix(".") ? host.dropLast() : host[...]
            guard !domain.isEmpty, domain.count <= 253,
                  domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                      (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                      label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
                  }) else { return nil }
        }
        return url
    }

    static func resolveApplicationURL(
        bundleIdentifier: String,
        path: String?,
        bookmarkData: Data?
    ) throws -> URL {
        if let bookmarkData,
           let bookmarkedURL = try? SecurityScopedBookmarkService.resolve(bookmarkData),
           FileManager.default.fileExists(atPath: bookmarkedURL.path) {
            return bookmarkedURL
        }
        if let path, FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if !bundleIdentifier.isEmpty,
           let installedURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            return installedURL
        }
        throw OpenError.applicationUnavailable
    }

    private static func openApplication(at url: URL) async throws -> NSRunningApplication {
        try await withCheckedThrowingContinuation { continuation in
            NSWorkspace.shared.openApplication(
                at: url,
                configuration: NSWorkspace.OpenConfiguration()
            ) { application, error in
                if let error {
                    continuation.resume(throwing: OpenError.openFailed(error.localizedDescription))
                } else if let application {
                    continuation.resume(returning: application)
                } else {
                    continuation.resume(throwing: OpenError.applicationUnavailable)
                }
            }
        }
    }
}
