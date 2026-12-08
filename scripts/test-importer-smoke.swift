import AppKit
import SwiftUI
@testable import Stocked

/// Standalone offscreen view smoke, linked against the isolated native debug build.
/// It does not start the app, start Harvester, scan, call a service, or read user stores.
@main struct ImporterSmoke {
    enum Failure: Error { case fixtureSite, cache, invalidLayout }

    @MainActor
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let defaultsName = "StockedMacImporterSmoke." + UUID().uuidString
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        try await render(root.appendingPathComponent("empty"), defaults: defaults, seeded: false)
        try await render(root.appendingPathComponent("populated"), defaults: defaults, seeded: true)
        print("Offscreen rendered the actual importer in empty and synthetic populated states.")
    }

    @MainActor
    private static func render(_ root: URL, defaults: UserDefaults, seeded: Bool) async throws {
        let paths = AppPaths.live(root: root)
        let model = HarvestModel(pathsOverride: paths)
        if seeded {
            guard let site = HarvestModel.importerSiteProfiles("Example Kitchen | https://kitchen.example").first else {
                throw Failure.fixtureSite
            }
            let link = DiscoveredLink(url: "https://kitchen.example/lunch", title: "Lemon Bean Salad", imageURL: nil)
            let report = DiscoveryReport(
                sourceID: site.id, sourceName: site.name, startedAt: Date(timeIntervalSince1970: 1),
                finishedAt: Date(timeIntervalSince1970: 2), workingSeed: nil,
                candidates: [link], confirmed: [link], rejected: [], unverified: [], notes: []
            )
            let cacheFile = paths.sourceDiscoveryCache
                .appendingPathComponent(String(Hashing.sha256(site.id).prefix(24)))
                .appendingPathExtension("json")
            try JSONCoding.encoder().encode(report).write(to: cacheFile, options: .atomic)
            guard model.cachedReport(for: site.id)?.confirmed.first?.title == link.title else {
                throw Failure.cache
            }
            model.sources = [site]
            model.importText = link.url
            defaults.set(site.id, forKey: "stocked.importer.siteIDs")
        }
        let view = MacImporterView().environment(model).defaultAppStorage(defaults)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = host
        for _ in 0..<12 {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(15))
        }
        guard host.bounds.width > 900, host.bounds.height > 600,
              let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw Failure.invalidLayout
        }
        host.cacheDisplay(in: host.bounds, to: image)
        guard let png = image.representation(using: .png, properties: [:]), png.count > 5000 else {
            throw Failure.invalidLayout
        }
        try png.write(to: root.appendingPathComponent("importer.png"), options: .atomic)
        window.close()
    }
}
