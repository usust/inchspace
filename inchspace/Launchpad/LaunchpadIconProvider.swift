//
//  LaunchpadIconProvider.swift
//  inchspace
//
//  应用、目录和网站图标的统一异步入口。NSCache 避免滚动和分页时重复解码。
//

import AppKit
import Foundation

@MainActor
final class LaunchpadIconProvider {
    static let shared = LaunchpadIconProvider()

    private final class CachedIcon {
        let image: NSImage
        let retryAfter: Date?

        init(_ image: NSImage, isFallback: Bool) {
            self.image = image
            retryAfter = isFallback ? Date().addingTimeInterval(300) : nil
        }
    }

    private let cache = NSCache<NSString, CachedIcon>()

    private init() {
        cache.countLimit = 320
        cache.totalCostLimit = 48 * 1_024 * 1_024
    }

    func image(for item: LaunchItem) async -> NSImage {
        let key = item.iconCacheKey as NSString
        if let cached = cache.object(forKey: key), cached.retryAfter ?? .distantFuture > Date() { return cached.image }

        let image: NSImage
        var isFallback = false
        switch item.target {
        case let .application(bundleIdentifier, path):
            if let url = try? LaunchpadOpenService.resolveApplicationURL(
                bundleIdentifier: bundleIdentifier,
                path: path,
                bookmarkData: item.bookmarkData
            ) {
                image = NSWorkspace.shared.icon(forFile: url.path)
            } else {
                isFallback = true
                image = fallbackImage(named: "app.dashed", description: "应用")
            }

        case let .directory(path):
            let url = (try? item.bookmarkData.map(SecurityScopedBookmarkService.resolve)) ?? nil
            image = NSWorkspace.shared.icon(forFile: (url ?? URL(fileURLWithPath: path)).path)

        case let .website(rawURL):
            let downloaded = await websiteImage(iconReference: item.iconReference, rawURL: rawURL)
            isFallback = downloaded == nil
            image = downloaded ?? fallbackImage(named: "globe", description: "网站")
        }

        guard !Task.isCancelled, let icon = image.copy() as? NSImage else { return image }
        icon.size = NSSize(width: 128, height: 128)
        cache.setObject(CachedIcon(icon, isFallback: isFallback), forKey: key, cost: 128 * 128 * 4)
        return icon
    }

    func invalidate(_ item: LaunchItem) {
        cache.removeObject(forKey: item.iconCacheKey as NSString)
    }

    private func websiteImage(iconReference: String?, rawURL: String) async -> NSImage? {
        if let iconReference, let explicitURL = URL(string: iconReference) {
            if let image = await downloadImage(from: explicitURL) { return image }
        }

        guard !Task.isCancelled, let websiteURL = LaunchpadOpenService.normalizedWebsiteURL(from: rawURL) else { return nil }
        var iconURLs = await WebsiteMetadataService.metadata(for: websiteURL)?.iconURLs ?? []
        if let iconReference, let explicitURL = URL(string: iconReference) {
            iconURLs.removeAll { $0 == explicitURL }
        }
        if var components = URLComponents(url: websiteURL, resolvingAgainstBaseURL: false) {
            components.path = "/favicon.ico"
            components.query = nil
            components.fragment = nil
            if let fallbackURL = components.url, !iconURLs.contains(fallbackURL) {
                iconURLs.append(fallbackURL)
            }
        }

        for iconURL in iconURLs.prefix(3) {
            guard !Task.isCancelled else { return nil }
            if let image = await downloadImage(from: iconURL) { return image }
        }
        return nil
    }

    private func downloadImage(from iconURL: URL) async -> NSImage? {
        var request = URLRequest(url: iconURL)
        request.timeoutInterval = 5
        request.cachePolicy = .returnCacheDataElseLoad
        guard let (data, _) = await WebsiteMetadataService.download(request), !Task.isCancelled else { return nil }
        return NSImage(data: data)
    }

    private func fallbackImage(named symbolName: String, description: String) -> NSImage {
        NSImage(systemSymbolName: symbolName, accessibilityDescription: description)
            ?? NSImage(size: NSSize(width: 64, height: 64))
    }
}

extension LaunchItem {
    var iconCacheKey: String {
        "\(target.deduplicationKey)|\(iconReference ?? "")"
    }
}
