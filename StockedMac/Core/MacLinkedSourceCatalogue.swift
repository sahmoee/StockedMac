// MacLinkedSourceCatalogue.swift — Stocked for Mac adapter for LinkedSourceCompletion.swift.
//
// Linked shared-catalogue rows stay invisible until this Mac has completed them from the
// publisher page, one page at a time: a Shared Catalogue search completes up to
// `perSearchBudget` matches, browsing it completes up to `perBrowseBudget` more, and a slow
// background fill runs only on unmetered Wi-Fi/Ethernet, on AC power, outside Low Power Mode. Completed recipes join the Shared Catalogue list
// like approved rows, credited to the publisher with the original link. They are kept in
// their own store: never the approved-catalogue cache, the kitchen library or household sync,
// and they can't be queued for harvesting or publication.

import Foundation
import IOKit.ps
import os

@MainActor
final class MacLinkedSourceCatalogue {
    static let shared = MacLinkedSourceCatalogue()

    nonisolated static let perSearchBudget = 2
    nonisolated static let perBrowseBudget = 4
    nonisolated static let backgroundInterval: Duration = .seconds(30)
    nonisolated static let walkInterval: TimeInterval = 6 * 60 * 60
    /// A failed walk (network, or the revision changing mid-walk while this Mac publishes) retries after this.
    nonisolated static let walkRetryInterval: TimeInterval = 15 * 60
    /// An app launched as a unit-test host never walks the live linked route.
    nonisolated static let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    nonisolated static let origin = URL(string: "https://api.sowensstudios.com")!

    let store: LinkedSourceStore
    private let completer: LinkedSourceCompleter
    private let fetch: LinkedFetch
    private let skipsWalkInTestHost: Bool
    private var walkTask: Task<Void, Never>?
    private var completionTask: Task<Void, Never>?
    private var backgroundFill: LinkedBackgroundFill?
    private(set) var completed: [MacApprovedCatalogueRecipe] = []
    /// Called on the main actor whenever `completed` changes.
    var onChange: (() -> Void)?

    init(store: LinkedSourceStore = LinkedSourceStore(directory: LinkedSourceStore.defaultDirectory(folder: "com.sowens.StockedMac")),
         fetch: @escaping LinkedFetch = LinkedSourceTransport.live, spacing: Duration = .seconds(2),
         skipsWalkInTestHost: Bool = true) {
        self.skipsWalkInTestHost = skipsWalkInTestHost
        self.store = store
        self.fetch = fetch
        self.completer = LinkedSourceCompleter(store: store, fetch: fetch, spacing: spacing)
    }

    /// Keyless Stocked API only; never a publisher.
    func refreshIfStale() {
        guard walkTask == nil, !(skipsWalkInTestHost && Self.isTestHost) else { return }
        let store = self.store, fetch = self.fetch
        walkTask = Task { [weak self] in
            defer { self?.walkTask = nil }
            if let last = await store.lastWalkAt(), Date().timeIntervalSince(last) < Self.walkInterval { return }
            if let tried = await store.lastWalkAttemptAt(), Date().timeIntervalSince(tried) < Self.walkRetryInterval { return }
            _ = try? await LinkedCatalogueWalker.walk(origin: Self.origin, store: store, fetch: fetch)
            await self?.reload()
            self?.startBackgroundFill()
        }
    }

    /// Tombstones and approved ids from an approved-recipes page.
    func observe(withdrawn: [String], approvedIDs: [String]) async {
        var changed = false
        if !withdrawn.isEmpty { changed = await store.withdraw(withdrawn) }
        if !approvedIDs.isEmpty, await store.noteApproved(approvedIDs) { changed = true }
        if changed { await reload() }
    }

    func reload() async {
        let store = self.store
        // Photos stay on disk (shown by file URL); reading every one here cost ~840 MB per reload.
        let items = await store.completedRecipes(includePhotoBytes: false)
        completed = items.map { Self.entry($0, photoFile: store.photoFile(for: $0.row.id)) }
        onChange?()
    }

    /// A Shared Catalogue search may complete a couple of matching linked rows.
    func noteSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        requestCompletion(query: trimmed, budget: Self.perSearchBudget)
    }

    /// Browsing the Shared Catalogue completes up to `perBrowseBudget` due rows.
    func noteBrowse() { requestCompletion(query: nil, budget: Self.perBrowseBudget) }

    /// Slow background fill: one page per `backgroundInterval`, only on unmetered Wi-Fi/Ethernet,
    /// on AC power and outside Low Power Mode. Never in a unit-test host unless conditions are injected.
    func startBackgroundFill(conditions: (@Sendable () async -> Bool)? = nil, interval: Duration = MacLinkedSourceCatalogue.backgroundInterval) {
        guard conditions != nil || !(skipsWalkInTestHost && Self.isTestHost) else { return }
        let fill = backgroundFill ?? LinkedBackgroundFill(store: store, completer: completer, interval: interval,
                                                         conditions: conditions ?? Self.macAllowsBackgroundFill)
        if backgroundFill == nil {
            backgroundFill = fill
            Task { await fill.setOnCompleted { [weak self] _ in await self?.reload() } }
        }
        Task { await fill.start() }
    }

    func stopBackgroundFill() async { await backgroundFill?.stop() }

    @Sendable nonisolated static func macAllowsBackgroundFill() async -> Bool {
        guard LinkedNetworkMonitor.shared.isUnmetered, !ProcessInfo.processInfo.isLowPowerModeEnabled,
              let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return false }
        let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        return type == kIOPMACPowerKey
    }

    private func requestCompletion(query: String?, budget: Int) {
        guard completionTask == nil else { return }
        let store = self.store, completer = self.completer
        completionTask = Task { [weak self] in
            defer { self?.completionTask = nil }
            let due = await store.dueCandidates(matching: query, limit: budget)
            guard !due.isEmpty else { return }
            let done = await completer.complete(due)
            if !done.isEmpty { await self?.reload() }
        }
    }

    func waitForCompletion() async { await completionTask?.value }
    func waitForWalk() async { await walkTask?.value }

    nonisolated static func entry(_ item: LinkedCompletedRecipe, photoFile: URL?) -> MacApprovedCatalogueRecipe {
        let row = item.row
        var recipe = UserRecipe(title: row.title)
        recipe.id = UUID(uuidString: String(row.id.prefix(32)).uuidFormatted) ?? UUID()
        recipe.instructions = item.completion.steps
        recipe.ingredients = row.ingredients.map { RecipeIngredient(name: $0, amount: "") }
        recipe.imageData = item.photo.isEmpty ? nil : item.photo
        // The photo shown is the verified local copy; nothing reloads it from the publisher.
        recipe.imageURL = photoFile?.absoluteString
        recipe.imageValidatedAt = item.completion.completedAt
        recipe.sourceURL = row.sourceURL
        recipe.sourceName = row.attribution
        recipe.imageAttribution = "Photo: \(row.attribution)"
        recipe.tags = row.tags
        recipe.categories = row.categories
        recipe.cuisine = row.cuisine
        recipe.servings = row.servings ?? 4
        recipe.prepTime = row.prepTime
        recipe.cookTime = row.cookTime
        recipe.collectionSavedByUser = false
        recipe.lastWriterID = "linked-local"
        return MacApprovedCatalogueRecipe(catalogueID: row.id, recipe: recipe, totalTime: nil, linkedLocal: true)
    }
}

private extension String {
    /// 32 hex characters as a UUID string (8-4-4-4-12).
    nonisolated var uuidFormatted: String {
        guard count == 32 else { return self }
        let c = Array(self)
        return [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(c[$0]) }.joined(separator: "-")
    }
}
