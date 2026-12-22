//
//  UpdateManager.swift
//  inchspace
//
//  Owns the single Sparkle controller for the complete application lifetime.
//

import AppKit
import Combine
import Foundation
import Sparkle

@MainActor
final class UpdateManager: ObservableObject {
    private static let placeholderPublicKeys = [
        "YOUR_SPARKLE_PUBLIC_ED25519_KEY",
        "SPARKLE_PUBLIC_KEY_REQUIRED",
    ]

    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticallyChecksForUpdates = false

    private let updaterController: SPUStandardUpdaterController?
    private let updateAlerts = UpdateAlertDelegate()

    var updater: SPUUpdater? {
        updaterController?.updater
    }

    var isConfigured: Bool {
        updaterController != nil
    }

    init(bundle: Bundle = .main) {
        guard NSClassFromString("XCTestCase") == nil, Self.hasProductionUpdateConfiguration(in: bundle) else {
            updaterController = nil
            return
        }

        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: updateAlerts,
            userDriverDelegate: nil
        )
        updaterController = controller

        controller.updater.publisher(for: \.canCheckForUpdates, options: [.initial, .new])
            .assign(to: &$canCheckForUpdates)
        controller.updater.publisher(for: \.automaticallyChecksForUpdates, options: [.initial, .new])
            .assign(to: &$automaticallyChecksForUpdates)
    }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        updaterController?.checkForUpdates(nil)
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        guard let updater else { return }
        updater.automaticallyChecksForUpdates = enabled
    }

    private static func hasProductionUpdateConfiguration(in bundle: Bundle) -> Bool {
        guard
            let feedURLString = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String,
            let feedURL = URL(string: feedURLString),
            feedURL.scheme?.lowercased() == "https",
            let publicKey = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
            !placeholderPublicKeys.contains(publicKey),
            Data(base64Encoded: publicKey)?.count == 32
        else {
            return false
        }

        return true
    }
}

@MainActor
private final class UpdateAlertDelegate: NSObject, SPUUpdaterDelegate {
    private var announcedVersion: String?
    private var ready: AnyCancellable?

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        guard PetAlertSink.shared.isEnabled(.updates), item.versionString != announcedVersion else { return }
        let version = item.displayVersionString
        announcedVersion = item.versionString
        // Sparkle may still be downloading. Its own driver handles skip, installation and re-launch.
        ready = updater.publisher(for: \.canCheckForUpdates, options: [.initial, .new])
            .first(where: { $0 }).sink { [weak updater] _ in
                PetAlertSink.shared.post(PetAlert(
                    kind: .updates, title: "寸空间有新版本", detail: "版本 \(version)", mood: .success,
                    actions: [PetAlertAction("查看更新") { [weak updater] in
                        guard let updater, updater.canCheckForUpdates else { return }
                        NSApp.activate()
                        updater.checkForUpdates()
                    }], isValid: { [weak updater] in updater?.canCheckForUpdates == true }
                ))
            }
    }
}
