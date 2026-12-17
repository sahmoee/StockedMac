// StockedMacApp.swift — the entry point for Stocked for Mac.
//
// This is a standalone macOS app, not the iPhone app running in a window. It has its own
// project, its own bundle identifier (com.sowens.StockedMac) and its own version line.
// What it shares with the phone is the data: join the same household code and the two
// stay in step over the same Worker endpoints.
//
// Scenes:
//   • the main window   — recipe sites, queue, and imported recipes
//   • Settings          — the standard ⌘, panel
//   • detached recipe and quick-capture windows used by existing Mac integrations
//
// Deployment target is macOS 14. That is deliberate: nothing here needs an API newer
// than Sonoma, so the app runs on the Macs people actually have rather than only the
// newest one.

import SwiftUI
import AppKit
import Observation

@main
struct StockedMacApp: App {

    @State private var store = MacKitchenStore()
    @State private var sync  = MacHouseholdSync()
    /// Legacy navigation state is kept for existing auxiliary windows.
    @State private var navigation = MacNavigation()
    @State private var auth = MacAppleAuth()
    /// The importer and auxiliary windows use the same existing Harvester store.
    @State private var harvest = HarvestModel()
    @State private var catalog = CatalogModel()
    @State private var desktop = MacDesktopExperience()
    @State private var recipeInbox = MacRecipeFolderInbox()
    @State private var didStart = false

    init() {
        // Recipe rows live in MacKitchenStore's atomic Application Support cache. Keep
        // cacheable catalogue responses and remote artwork on disk too, so visible cards
        // survive relaunch while the bounded background updater revalidates them.
        URLCache.shared = URLCache(memoryCapacity: 32 * 1024 * 1024,
                                   diskCapacity: 256 * 1024 * 1024)
    }

    /// Observe app-owned stores rather than a window, so the Dock stays current in the background.
    @MainActor
    private static func observeQueueBadge(harvest: HarvestModel, inbox: MacRecipeFolderInbox) {
        let count = withObservationTracking {
            harvest.importerQueueCount(inboxFileCount: inbox.queue.count)
        } onChange: { [weak harvest, weak inbox] in
            // Observation fires before mutation and is one-shot. Read the latest committed values.
            Task { @MainActor in
                guard let harvest, let inbox else { return }
                observeQueueBadge(harvest: harvest, inbox: inbox)
            }
        }
        let label = count > 0 ? String(count) : nil
        if NSApp.dockTile.badgeLabel != label {
            NSApp.dockTile.badgeLabel = label
        }
    }

    var body: some Scene {

        WindowGroup {
            MacImporterView()
                .studioAgeGate()
                .environment(store)
                .environment(sync)
                .environment(navigation)
                .environment(auth)
                .environment(harvest)
                .environment(catalog)
                .environment(desktop)
                .environment(recipeInbox)
                // Optional design variant; Current applies only SwiftUI defaults.
                .macDesignVariantRoot()
                .frame(minWidth: MacTheme.minWindowWidth,
                       minHeight: MacTheme.minWindowHeight)
                // A gentle fade rather than a hard swap, so signing in doesn't feel like
                // the window was replaced underneath you.
                .animation(.easeInOut(duration: 0.22), value: auth.isSignedIn)
                .task {
                    // `.task` on the root view can run again if the window is recreated,
                    // so this is guarded — loading twice would be harmless but pulling
                    // twice is a wasted round trip.
                    // The XCTest host shares this app's container; it must never load, sync or retry shares.
                    guard !didStart, !MacLinkedSourceCatalogue.isTestHost else { return }
                    didStart = true
                    Self.observeQueueBadge(harvest: harvest, inbox: recipeInbox)
                    store.sync = sync
                    store.writerID = sync.memberID
                    // File reads, JSON decoding and recipe repair run off the main actor so a large
                    // library never freezes the window; the sync engine still waits for it below.
                    await store.loadInBackground()
                    MacPublicRecipeSync.shared.start(store: store)
                    // StockedMac is recipe-only. Keep household transport compatible
                    // with iOS while excluding every non-recipe collection.
                    sync.syncInventory = false
                    sync.syncGrocery = false
                    sync.syncPlan = false
                    sync.syncRecipes = true
                    sync.persistPreferences()
                    // Keep the existing kitchen bridge for auxiliary import flows.
                    // Public sharing uses its own explicit rights-attested queue.
                    harvest.kitchen = store
                    harvest.start(importerWorkspace: true)
                    // The recipe drop folder (e.g. Oaklyn Recipe Scout's inbox) was never
                    // started, so new files only appeared after a manual "Scan now".
                    recipeInbox.start()
                    // The session is only needed by the AI routes, and getting it wrong
                    // must never block the kitchen from opening — so it is fired off
                    // rather than awaited in line with the pull.
                    Task { await auth.refreshSessionIfNeeded() }
                    if sync.isJoined {
                        // Not a plain pull. If this Mac is joined and holding nothing, the
                        // launch pull asks for the entire household with both watermarks at
                        // zero — the only question the server cannot answer "nothing new"
                        // to. That makes an empty joined Mac self-correcting on every
                        // launch, whatever an earlier build left on disk.
                        await sync.pullAtLaunch(into: store)
                        await sync.refreshPresence()
                        // Keeps this Mac within a few seconds of the phones for as long as
                        // the app is open, which is the whole point of a desktop app that
                        // lives in the corner of the screen all day.
                        sync.startAutoSync(store: store)
                    }

                }
        }
        .defaultSize(width: 1140, height: 760)
        // The sidebar plus a detail pane needs a floor; below it the layout stops being
        // useful rather than merely tight.
        .windowResizability(.contentMinSize)


        WindowGroup("Recipe", id: "recipe", for: UUID.self) { $recipeID in
            if let recipeID {
                MacDetachedRecipeView(recipeID: recipeID)
                    .environment(store)
                    .environment(sync)
                    .environment(navigation)
                    .environment(harvest)
                    .environment(desktop)
                    .macThemedSurface()
                    .frame(minWidth: 560, minHeight: 460)
            } else {
                MacEmpty(title: "Recipe unavailable", message: "Choose a recipe from the main window.", systemImage: "book")
                    .macThemedSurface()
            }
        }
        .defaultSize(width: 820, height: 720)

        Settings {
            MacSettingsView()
                .environment(store)
                .environment(sync)
                .environment(auth)
                .environment(desktop)
                .macDesignVariantRoot()
                .frame(minWidth: 560, idealWidth: 680, minHeight: 520, idealHeight: 620)
        }


    }
}

// MARK: - Menu bar panel

struct MacMenuBarView: View {
    @Environment(MacKitchenStore.self) private var store
    @Environment(MacHouseholdSync.self) private var sync
    @Environment(HarvestModel.self) private var harvest
    @Environment(MacDesktopExperience.self) private var desktop
    @Environment(\.openWindow) private var openWindow
    @State private var query = ""

    /// Quick search from the menu bar: title matches first, capped for instant typing.
    private var matches: [UserRecipe] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needle.count >= 2 else { return [] }
        var found: [UserRecipe] = []
        for recipe in store.recipes where recipe.title.localizedCaseInsensitiveContains(needle) {
            found.append(recipe)
            if found.count == 6 { break }
        }
        return found
    }

    private func open(_ recipe: UserRecipe) {
        desktop.noteViewed(recipe.id)
        openWindow(id: "recipe", value: recipe.id)
        NSApp.activate(ignoringOtherApps: true)
        query = ""
    }

    private var recent: [UserRecipe] {
        let viewed = desktop.recentRecipes(in: store.recipes)
        if !viewed.isEmpty { return Array(viewed.prefix(5)) }
        return Array(store.recipes.sorted { $0.updatedAt > $1.updatedAt }.prefix(5))
    }
    private var needsReview: Int {
        harvest.recipes.filter { $0.reviewState == .needsReview }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Stocked").font(.headline)
                Spacer()
                Text("\(store.recipes.count) recipes")
                    .font(.caption).foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find a recipe", text: $query)
                    .textFieldStyle(.plain)
                    .onSubmit { if let first = matches.first { open(first) } }
                    .accessibilityLabel("Find a recipe")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                }
            }
            .padding(6)
            .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))

            if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                if matches.isEmpty {
                    Text(query.count < 2 ? "Keep typing…" : "No recipe titles match.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(matches) { recipe in
                            Button { open(recipe) } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "book.closed").foregroundStyle(MacTheme.gold).frame(width: 14)
                                    Text(recipe.title).lineLimit(1)
                                    Spacer(minLength: 6)
                                    Text(recipe.cuisine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .font(.callout)
                        }
                    }
                }
                Divider()
            }

            HStack(spacing: 8) {
                MacPill(text: "\(harvest.queuedURLCount) queued", tint: .secondary, systemImage: "link")
                MacPill(text: "\(needsReview) review", tint: needsReview > 0 ? .orange : .secondary,
                        systemImage: "checklist")
            }

            if recent.isEmpty {
                Text("No recipes on this Mac yet.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                MacSectionHeader(title: desktop.recentRecipeIDs.isEmpty ? "Recently updated" : "Recently viewed")
                ForEach(recent) { recipe in
                    Button { open(recipe) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: recipe.isFavorited ? "star.fill" : "book.closed")
                            .foregroundStyle(recipe.isFavorited ? MacTheme.gold : .secondary)
                            .frame(width: 14)
                        Text(recipe.title).font(.callout).lineLimit(1)
                        Spacer(minLength: 8)
                        if !recipe.cuisine.isEmpty {
                            Text(recipe.cuisine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            HStack {
                Button("Open Stocked") {
                    NSApp.activate(ignoringOtherApps: true)
                    for window in NSApp.windows where window.canBecomeMain {
                        window.makeKeyAndOrderFront(nil)
                        break
                    }
                }
                Spacer()
                if sync.isJoined {
                    Button("Sync") {
                        Task { await sync.syncNow(store: store) }
                    }
                    .disabled(sync.status.isBusy)
                }
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.link)
            .font(.callout)
        }
        .padding(14)
    }

}
