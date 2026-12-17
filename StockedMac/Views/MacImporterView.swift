import SwiftUI
import UniformTypeIdentifiers

/// Local operator workflow over the existing Harvester and Stocked stores.
struct MacImporterView: View {
    private enum Step: String, CaseIterable, Identifiable {
        case sites = "Sites", search = "Search", queue = "Queue", shared = "Shared Catalogue"
        var id: Self { self }
        var icon: String {
            switch self {
            case .sites: "globe"
            case .search: "magnifyingglass"
            case .queue: "tray.and.arrow.down"
            case .shared: "books.vertical"
            }
        }
    }

    @Environment(HarvestModel.self) private var harvest
    @Environment(MacKitchenStore.self) private var kitchen
    @Environment(MacRecipeFolderInbox.self) private var recipeInbox
    @State private var sharedCatalogue = MacPublicRecipeSync.shared
    @State private var sharedQuery = ""
    @State private var sharedVisibleLimit = 80
    @State private var sharedDetail: MacApprovedCatalogueRecipe?
    @State private var sharedMatches: [MacApprovedCatalogueRecipe] = []
    @State private var sharedAppliedQuery = ""
    @AppStorage("stocked.importer.siteIDs") private var savedIDs = ""
    @State private var step: Step = .sites
    @State private var siteID: String?
    @State private var siteCuisineID: String?
    @State private var categoryID: String?
    @State private var picked = Set<String>()
    @State private var filter = ""
    @State private var searchQuery = ""
    @State private var suggestedSiteFilter = ""
    @State private var siteDraft = ""
    @State private var linkDraft = ""
    @State private var showSiteSheet = false
    @State private var showPortable = false
    @State private var showHousehold = false
    @State private var openSiteFile = false
    @State private var savingSites = false
    @State private var siteMessage = ""
    @State private var report: DiscoveryReport?
    @State private var detail: RecipeDraft?
    @State private var mobileLinks: [HarvestCloudSync.MobileLink] = []
    @State private var checkingMobileLinks = false
    @State private var mobileLinkMessage = ""

    private var ids: [String] { savedIDs.split(separator: "\n").map(String.init) }
    private var sites: [SourceProfile] {
        let sources = Dictionary(harvest.sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { sources[$0] }
    }
    private var siteCuisinesByID: [String: [RecipeBrowseCategory]] {
        Dictionary(sites.map { ($0.id, ImporterBrowseEvidence.siteCuisines(tags: $0.tags)) }, uniquingKeysWith: { first, _ in first })
    }
    private var availableSiteCuisines: [RecipeBrowseCategory] {
        Set(siteCuisinesByID.values.flatMap { $0 }).sorted(by: cuisineOrder)
    }
    private var visibleSites: [SourceProfile] {
        let cuisines = siteCuisinesByID
        return sites.compactMap { site -> (site: SourceProfile, firstCuisine: String?)? in
            let labels = cuisines[site.id] ?? []
            if let siteCuisineID, !labels.contains(where: { $0.id == siteCuisineID }) { return nil }
            return (site, labels.sorted(by: cuisineOrder).first?.name)
        }.sorted { lhs, rhs in
            switch (lhs.firstCuisine, rhs.firstCuisine) {
            case (let left?, let right?) where left != right:
                return left.localizedStandardCompare(right) == .orderedAscending
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.site.name.localizedStandardCompare(rhs.site.name) == .orderedAscending
            }
        }.map { $0.site }
    }

    private func cuisineOrder(_ lhs: RecipeBrowseCategory, _ rhs: RecipeBrowseCategory) -> Bool {
        lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    private var suggestedSites: [SourceProfile] {
        let saved = Set(ids)
        let query = suggestedSiteFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        return harvest.sources.filter {
            $0.enabled && $0.discoveryMode.supportsDiscovery && !saved.contains($0.id) &&
            (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.baseURL.localizedCaseInsensitiveContains(query) ||
             ImporterBrowseEvidence.siteCuisines(tags: $0.tags).contains(where: { $0.name.localizedCaseInsensitiveContains(query) }))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var searchResults: [DiscoveredLink] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2 else { return [] }
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        var seen = Set<String>()
        var results: [DiscoveredLink] = []
        for site in sites {
            let hubs = ImporterBrowseEvidence.collectionKeys(harvest.browseCategories(for: [site.id]))
            for link in harvest.cachedReport(for: site.id)?.confirmed ?? [] where !hubs.contains(ImporterBrowseEvidence.key(link.url)) {
                let title = name(link)
                guard terms.allSatisfy({
                    title.localizedCaseInsensitiveContains($0) || link.url.localizedCaseInsensitiveContains($0)
                }), seen.insert(ImporterBrowseEvidence.key(link.url)).inserted else { continue }
                results.append(link)
                if results.count == 100 { return results }
            }
        }
        return results
    }

    private var chosenSite: SourceProfile? { visibleSites.first { $0.id == siteID } }
    private var categories: [SourceCategory] {
        guard let siteID else { return [] }
        return harvest.browseCategories(for: [siteID])
    }
    private var chosenCategory: SourceCategory? { categories.first { $0.id == categoryID } }
    private var queued: Set<String> { Set(harvest.queuedURLs) }
    private var scanBusy: Bool { harvest.isDiscovering || harvest.isAutopilotRunning && !harvest.isImporting && !harvest.isBulkVerifying }
    private var working: Bool { harvest.isAutopilotRunning || harvest.isBulkVerifying || harvest.isImporting }
    private var matchedLinks: [DiscoveredLink] {
        let raw = report?.confirmed ?? []
        let included = chosenCategory.map { harvest.cachedRecipes(for: $0) }
        let links = ImporterBrowseEvidence.recipes(
            confirmed: raw, collectionKeys: ImporterBrowseEvidence.collectionKeys(categories),
            includeURLs: included
        )
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return links.filter {
            query.isEmpty || name($0).localizedCaseInsensitiveContains(query) || $0.url.localizedCaseInsensitiveContains(query)
        }.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    }

    var body: some View {
        catalogueWorkspace
            .sheet(item: $detail) { recipeDetails($0) }
            .sheet(isPresented: $showHousehold) { householdSheet }
            .macThemedSurface()
    }

    private var catalogueWorkspace: some View {
        siteWorkspace
            .sheet(isPresented: $showPortable) { MacRecipeInterchangeView(isExportOnly: true).macThemedSurface() }
            .sheet(item: $sharedDetail) { entry in sharedRecipeDetails(entry) }
            .task(id: sharedSearchRevision) { await updateSharedSearch() }
    }

    private var siteWorkspace: some View {
        NavigationSplitView { importerSidebar } detail: { workspaceDetail }
            .navigationSplitViewStyle(.prominentDetail)
            .navigationTitle("Stocked Recipe Importer")
            .onChange(of: availableSiteCuisines.map(\.id)) { _, cuisines in
                if let siteCuisineID, !cuisines.contains(siteCuisineID) { self.siteCuisineID = nil }
            }
            .task(id: visibleSites.map(\.id)) { selectAvailableSite() }
            .onChange(of: harvest.discoveryReport?.finishedAt) { _, _ in
                if let latest = harvest.discoveryReport, latest.sourceID == siteID {
                    report = harvest.cachedReport(for: latest.sourceID) ?? latest
                }
            }
            .onChange(of: harvest.isDiscovering) { _, busy in if !busy { reloadReport() } }
            .sheet(isPresented: $showSiteSheet) {
                sitesSheet.fileImporter(
                    isPresented: $openSiteFile, allowedContentTypes: [.plainText, .commaSeparatedText],
                    allowsMultipleSelection: false, onCompletion: readList
                )
            }
    }

    private var importerSidebar: some View {
        List {
            Section("Recipe Importer") {
                ForEach(Step.allCases) { item in stepRow(item) }
            }
            if step == .sites, !sites.isEmpty {
                Section("Your Sites") {
                    siteCuisinePicker
                    ForEach(visibleSites) { site in siteRow(site) }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 205, ideal: 235, max: 300)
        .safeAreaInset(edge: .bottom) { addSitesButton }
    }

    private func stepRow(_ item: Step) -> some View {
        Button {
            step = item
        } label: {
            HStack {
                Label(item.rawValue, systemImage: item.icon)
                Spacer()
                Text("\(count(item))").monospacedDigit().foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(step == item ? .isSelected : [])
        .listRowBackground(step == item ? Color.accentColor.opacity(0.13) : Color.clear)
    }

    private var siteCuisinePicker: some View {
        Picker("Site Cuisine", selection: $siteCuisineID) {
            Text("All Cuisines").tag(String?.none)
            ForEach(availableSiteCuisines) { cuisine in
                Text(cuisine.name).tag(Optional(cuisine.id))
            }
        }.disabled(availableSiteCuisines.isEmpty)
         .accessibilityIdentifier("importer-site-cuisine")
    }

    private func siteRow(_ site: SourceProfile) -> some View {
        Button {
            selectSite(site.id)
        } label: {
            HStack {
                Label(site.name, systemImage: "globe")
                Spacer()
                if let saved = harvest.cacheSummary(for: site.id) {
                    Text("\(saved.resultCount)").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(site.id == siteID ? .isSelected : [])
        .listRowBackground(site.id == siteID ? Color.accentColor.opacity(0.08) : Color.clear)
        .contextMenu {
            Button("Remove from My Sites") { removeSite(site.id) }
        }
    }

    private var addSitesButton: some View {
        Button {
            showSiteSheet = true
        } label: {
            Label("Add Recipe Sites", systemImage: "plus")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .buttonStyle(.borderless)
        .keyboardShortcut("n", modifiers: .command)
        .accessibilityIdentifier("importer-add-sites")
    }

    private var workspaceDetail: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            selectedPage
            Divider()
            statusFooter
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .macDesignVariantCanvas()
    }

    @ViewBuilder private var selectedPage: some View {
        switch step {
        case .sites: sitePage
        case .search: searchPage
        case .queue: queuePage
        case .shared: sharedCataloguePage
        }
    }

    private var householdSheet: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Button("Done") { showHousehold = false }.keyboardShortcut(.cancelAction).padding()
            MacHouseholdView()
        }.frame(minWidth: 630, minHeight: 510).macThemedSurface()
    }

    private var sharedSearchRevision: SharedSearchRevision {
        .init(query: sharedQuery, generation: sharedCatalogue.catalogueGeneration, active: step == .shared)
    }

    private func updateSharedSearch() async {
        guard step == .shared else { return }
        let query = sharedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            sharedCatalogue.noteLinkedBrowse()
            sharedMatches = []
            sharedAppliedQuery = ""
            sharedVisibleLimit = 80
            return
        }
        do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
        sharedCatalogue.noteLinkedSearch(query)
        let snapshot = sharedCatalogue.catalogueRecipes
        let filtering = Task.detached(priority: .utility) { () -> [MacApprovedCatalogueRecipe] in
            Self.matchingCatalogueRecipes(snapshot, query: query)
        }
        let filtered = await withTaskCancellationHandler {
            await filtering.value
        } onCancel: {
            filtering.cancel()
        }
        guard !Task.isCancelled else { return }
        sharedMatches = filtered
        sharedAppliedQuery = query
        sharedVisibleLimit = 80
    }

    nonisolated private static func matchingCatalogueRecipes(
        _ snapshot: [MacApprovedCatalogueRecipe], query: String
    ) -> [MacApprovedCatalogueRecipe] {
        var result: [MacApprovedCatalogueRecipe] = []
        for value in snapshot {
            guard !Task.isCancelled else { return [] }
            let recipe = value.recipe
            if recipe.title.localizedCaseInsensitiveContains(query)
                || (recipe.sourceName?.localizedCaseInsensitiveContains(query) ?? false)
                || recipe.cuisine.localizedCaseInsensitiveContains(query)
                || recipe.tags.contains(where: { $0.localizedCaseInsensitiveContains(query) })
                || recipe.ingredients.contains(where: { $0.name.localizedCaseInsensitiveContains(query) }) {
                result.append(value)
            }
        }
        return result
    }

    private func readList(_ result: Result<[URL], Error>) {
        do {
            guard let url = try result.get().first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: 256_001) ?? Data()
            guard data.count <= 256_000, let contents = String(data: data, encoding: .utf8) else {
                siteMessage = "Choose a UTF‑8 list under 256 KB."
                return
            }
            siteDraft = contents
            siteMessage = "Review the list, then choose Add Sites."
        } catch {
            siteMessage = "Couldn’t open the list: \(error.localizedDescription)"
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 5) {
                Text(step.rawValue).font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if step == .sites, !visibleSites.isEmpty {
                Button(siteCuisineID == nil ? "Scan All Sites" : "Scan Matching Sites", systemImage: "arrow.clockwise") {
                    scan(visibleSites.map(\.id), refresh: false)
                }
                    .disabled(working)
                Button("Add Sites", systemImage: "plus") { showSiteSheet = true }
                    .buttonStyle(.borderedProminent)
            }
            if step == .shared {
                Menu("Options", systemImage: "ellipsis.circle") {
                    Button("Export Existing Recipes", systemImage: "doc.badge.arrow.up") { showPortable = true }
                }
            }
            Button("Household Sync", systemImage: "person.2") { showHousehold = true }
                .accessibilityIdentifier("importer-household-sync")
        }
        .padding(24)
    }

    private var subtitle: String {
        switch step {
        case .sites: "Scan recipe websites, then choose what to queue."
        case .search: "Find recipes across all your scanned sites."
        case .queue: "Import in batches. Your waiting links stay here when you close the app."
        case .shared: "Every recipe in Stocked, including the ones you imported."
        }
    }

    @ViewBuilder private var sitePage: some View {
        if let site = chosenSite {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(site.name).font(.title2.weight(.semibold))
                        Text(site.baseURL).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    if scanBusy {
                        Button("Stop Scan", role: .cancel) {
                            harvest.cancelAutoRotate()
                            harvest.cancelDiscovery()
                        }
                    }
                    Button(report == nil ? "Scan Site" : "Refresh Site", systemImage: "arrow.clockwise") {
                        scan([site.id], refresh: true)
                    }.buttonStyle(.borderedProminent)
                     .disabled(working || !site.enabled || !site.discoveryMode.supportsDiscovery)
                    .accessibilityIdentifier("importer-scan")
                }
                if scanBusy {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("\(harvest.discoveryProgress.phase) · \(harvest.discoveryProgress.pagesFetched) pages checked")
                    }.font(.callout)
                }
                if let report {
                    Text("Saved \(report.finishedAt.formatted(date: .abbreviated, time: .shortened)) · \(report.confirmed.count) verified recipes")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let issue = harvest.discoveryFailure {
                    Label(issue, systemImage: "exclamationmark.circle").font(.callout)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Picker("Collection", selection: $categoryID) {
                        Text("All Verified Recipes").tag(String?.none)
                        ForEach(ImporterBrowseEvidence.CollectionKind.allCases, id: \.self) { kind in
                            let collections = categories.filter { ImporterBrowseEvidence.collectionKind($0) == kind }
                            if !collections.isEmpty {
                                Section(kind.rawValue) {
                                    ForEach(collections) { category in
                                        Text(category.name).tag(Optional(category.id))
                                    }
                                }
                            }
                        }
                    }.disabled(categories.isEmpty)
                     .accessibilityIdentifier("importer-site-collection")
                    Spacer()
                    TextField("Filter recipes", text: $filter).textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 250)
                }
                .onChange(of: categoryID) { _, _ in picked.removeAll() }
                recipeResults
            }
            .padding(24)
        } else if siteCuisineID != nil {
            ContentUnavailableView {
                Label("No Sites Match This Cuisine", systemImage: "globe")
            } description: {
                Text("Choose another cuisine or show all saved sites.")
            } actions: {
                Button("Show All Cuisines") { siteCuisineID = nil }
            }
        } else {
            ContentUnavailableView {
                Label("Add Your Recipe Sites", systemImage: "globe")
            } description: {
                Text("Paste a list or open a text file with one website per line.")
            } actions: {
                Button("Add Recipe Sites") { showSiteSheet = true }.buttonStyle(.borderedProminent)
            }
            .accessibilityIdentifier("importer-sites-empty")
        }
    }

    @ViewBuilder private var recipeResults: some View {
        let links = matchedLinks
        if links.isEmpty {
            ContentUnavailableView(
                filter.isEmpty ? (report == nil ? "No Scan Yet" : "No Recipes in This View") : "No Matching Recipes",
                systemImage: "magnifyingglass",
                description: Text(report == nil ? "Scan this site to find recipe pages and categories." : "Try another collection, rescan the source to verify more recipes, or clear the filter.")
            )
        } else {
            List(links, id: \.url) { link in
                let alreadyQueued = queued.contains(link.url)
                Toggle(isOn: Binding(get: { picked.contains(link.url) || alreadyQueued }, set: { value in
                    if value { picked.insert(link.url) } else { picked.remove(link.url) }
                })) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(name(link)).fontWeight(.medium)
                        Text(URL(string: link.url)?.host() ?? link.url)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.checkbox)
                .disabled(alreadyQueued)
                .accessibilityHint(alreadyQueued ? "Already in the import queue" : "Select this recipe for the queue")
                .padding(.vertical, 3)
            }.listStyle(.inset)
             .accessibilityIdentifier("importer-found-recipes")
            HStack {
                Button("Select Visible") { picked.formUnion(links.lazy.map(\.url).filter { !queued.contains($0) }) }
                Button("Clear Selection") { picked.removeAll() }.disabled(picked.isEmpty)
                Spacer()
                Button("Queue \(picked.count) Selected", systemImage: "plus.circle") {
                    harvest.appendImportURLs(links.map(\.url).filter { picked.contains($0) } + picked.subtracting(links.map(\.url)).sorted())
                    picked.removeAll()
                }.buttonStyle(.borderedProminent).disabled(picked.isEmpty)
            }
        }
    }

    private var searchPage: some View {
        let results = searchResults
        return VStack(alignment: .leading, spacing: 14) {
            TextField("Search scanned sites", text: $searchQuery)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("importer-global-search")
            if results.isEmpty {
                ContentUnavailableView(
                    searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).count < 2 ? "Search Recipes" : "No Matching Recipes",
                    systemImage: "magnifyingglass",
                    description: Text("Scan one or more recipe sites first. Search checks saved results without starting an import.")
                )
            } else {
                List(results, id: \.url) { link in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(name(link)).fontWeight(.medium)
                            Text(URL(string: link.url)?.host() ?? link.url).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(queued.contains(link.url) ? "Queued" : "Add to Queue") {
                            harvest.appendImportURLs([link.url])
                        }.disabled(queued.contains(link.url))
                    }
                }.listStyle(.inset)
                 .accessibilityIdentifier("importer-global-results")
            }
        }.padding(24)
    }

    private var queuePage: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                TextField("Paste a recipe URL", text: $linkDraft).textFieldStyle(.roundedBorder)
                    .onSubmit(addDirectLinks)
                Button("Add to Queue") { addDirectLinks() }.disabled(linkDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer(minLength: 8)
                if harvest.isImporting || harvest.isBulkVerifying {
                    Button("Stop", role: .cancel) {
                        if harvest.isImporting { harvest.cancelImport() } else { harvest.cancelBulkVerify() }
                    }
                    Button(harvest.isPaused ? "Resume" : "Pause") { harvest.togglePause() }
                }
                Button("Import Recipes", systemImage: "arrow.down.circle") {
                    harvest.importForReviewBatch()
                }
                .buttonStyle(.borderedProminent)
                .disabled(harvest.importerShareBatchHost == nil || working)
            }
            if let summary = harvest.cloudSyncStatus {
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }
            if harvest.isImporting || harvest.isBulkVerifying {
                let progress = harvest.isImporting ? harvest.importProgress : harvest.bulkVerifyProgress
                ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total))) {
                    Text("\(progress.completed) of \(progress.total) checked · \(progress.succeeded) succeeded")
                }
            }
            if !harvest.queuedURLs.isEmpty, harvest.importerShareBatchHost == nil, !working {
                Text("The first link needs review. Use a public HTTPS recipe address without extra parameters, or move a different recipe to the front.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            // The drop-folder card lived only in the Import Center, which this importer-only
            // app never presents, so Oaklyn batches could not be reviewed. Show it with the queue.
            MacRecipeFolderInboxView()
            HStack {
                Button("Check iPhone and iPad Imports", systemImage: "iphone.and.arrow.forward") {
                    Task { await refreshMobileLinks() }
                }
                .disabled(checkingMobileLinks)
                if !mobileLinkMessage.isEmpty {
                    Text(mobileLinkMessage).font(.caption).foregroundStyle(.secondary)
                }
            }
            if harvest.queuedURLs.isEmpty && harvest.lastFailures.isEmpty && unresolvedRecipes.isEmpty && mobileLinks.isEmpty {
                ContentUnavailableView("Your Queue Is Empty", systemImage: "tray", description: Text("Select recipes from Sites or paste a recipe URL here."))
                    .accessibilityIdentifier("importer-queue-empty")
            } else {
                List {
                    if !mobileLinks.isEmpty {
                        Section("Submitted from iPhone or iPad") {
                            ForEach(mobileLinks) { pending in
                                HStack {
                                    Text(pending.sourceURL.absoluteString).lineLimit(1)
                                    Spacer()
                                    if harvest.hasDeliveredMobileLink(pending.sourceURL) {
                                        Button("Confirm Shared") { Task { await confirmMobileLink(pending) } }
                                            .disabled(checkingMobileLinks)
                                    } else {
                                        Button("Add to Queue") { harvest.appendImportURLs([pending.sourceURL.absoluteString]) }
                                            .disabled(working || queued.contains(pending.sourceURL.absoluteString))
                                    }
                                }
                            }
                        }
                    }
                    if !harvest.queuedURLs.isEmpty {
                        Section("\(harvest.queuedURLs.count) Waiting") {
                            ForEach(harvest.queuedURLs, id: \.self) { url in
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(name(DiscoveredLink(url: url, title: nil, imageURL: nil)))
                                        Text(url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Button("Move to Front", systemImage: "arrow.up.to.line") { harvest.prioritizeQueuedURL(url) }
                                        .labelStyle(.iconOnly).help("Move to front")
                                    Button("Remove Recipe", systemImage: "minus.circle") { harvest.removeQueuedURL(url) }
                                        .labelStyle(.iconOnly).help("Remove from queue")
                                }.padding(.vertical, 3)
                            }
                        }
                    }
                    if !harvest.lastFailures.isEmpty {
                        Section("Needs a Retry") {
                            ForEach(harvest.lastFailures) { failure in
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(failure.url).lineLimit(1)
                                        Text(failure.reason).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("Queue Again") { harvest.appendImportURLs([failure.url]) }.disabled(working || queued.contains(failure.url))
                                }
                            }
                        }
                    }
                    if !unresolvedRecipes.isEmpty {
                        Section("Not in the Shared Catalogue Yet") {
                            if harvest.pendingLinkedShareCount > 0 {
                                Button("Send \(harvest.pendingLinkedShareCount) Waiting Recipes Now") { harvest.publishLinkedShares() }
                            }
                            ForEach(unresolvedRecipes) { recipe in
                                let reason = catalogueStatus(recipe)
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(recipe.title).fontWeight(.medium)
                                        Text(reason).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("Review") { openRecipe(recipe) }
                                }
                            }
                        }
                    }
                }.listStyle(.inset)
            }
            if harvest.canUndoQueueChange {
                Button("Undo Queue Change") { harvest.undoQueueChange() }
            }
        }.padding(24)
    }

    /// Imports that are not in the shared catalogue yet: waiting to send, or not a complete recipe.
    private var unresolvedRecipes: [RecipeDraft] {
        harvest.recipes.filter { recipe in
            if let linked = harvest.linkedShares[recipe.id] { return linked.sharedAt == nil }
            return harvest.importerShares[recipe.id].map { $0.sharedAt == nil } ?? false
        }
    }

    private func catalogueStatus(_ recipe: RecipeDraft) -> String {
        if let linked = harvest.linkedShares[recipe.id] {
            return linked.sharedAt == nil ? "Waiting to send to the shared catalogue." : "In the shared catalogue."
        }
        return harvest.importerShares[recipe.id]?.reviewReason ?? "Not shared."
    }

    private var completedRecipes: [RecipeDraft] {
        let unresolved = Set(unresolvedRecipes.map(\.id))
        return harvest.recipes.filter { !unresolved.contains($0.id) }
    }

    private func openRecipe(_ recipe: RecipeDraft) {
        detail = recipe
    }

    private struct SharedSearchRevision: Equatable {
        let query: String
        let generation: Int
        let active: Bool
    }

    /// One Shared Catalogue list: this Mac's imports first, then the catalogue feed.
    private enum CatalogueRow: Identifiable {
        case imported(RecipeDraft), shared(MacApprovedCatalogueRecipe)
        var id: String {
            switch self {
            case .imported(let recipe): "imported-" + recipe.id.uuidString
            case .shared(let entry): "shared-" + entry.catalogueID
            }
        }
    }

    /// Imports the catalogue feed has not echoed back yet, so no recipe is listed twice.
    private var importedCatalogueRecipes: [RecipeDraft] {
        let entries = sharedCatalogue.catalogueRecipes
        let ids = Set(entries.map(\.catalogueID))
        let urls = Set(entries.compactMap { $0.recipe.sourceURL })
        return completedRecipes.filter { recipe in
            if let id = harvest.linkedShares[recipe.id]?.catalogueID, ids.contains(id) { return false }
            return !urls.contains(recipe.source.url) && !(recipe.source.canonicalURL.map(urls.contains) ?? false)
        }
    }

    private func importedMatches(_ query: String) -> [RecipeDraft] {
        guard !query.isEmpty else { return importedCatalogueRecipes }
        return importedCatalogueRecipes.filter { recipe in
            recipe.title.localizedCaseInsensitiveContains(query)
                || recipe.source.host.localizedCaseInsensitiveContains(query)
                || recipe.cuisines.contains { $0.localizedCaseInsensitiveContains(query) }
                || recipe.ingredientSections.contains { $0.items.contains { $0.raw.localizedCaseInsensitiveContains(query) } }
        }
    }

    private func isShared(_ recipe: RecipeDraft) -> Bool {
        harvest.linkedShares[recipe.id]?.sharedAt != nil || harvest.importerShares[recipe.id]?.sharedAt != nil
    }

    private func catalogueRow(_ row: CatalogueRow) -> some View {
        Button {
            switch row {
            case .imported(let recipe): openRecipe(recipe)
            case .shared(let entry): sharedDetail = entry
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    switch row {
                    case .imported(let recipe):
                        Text(recipe.title).fontWeight(.medium)
                        Text(recipe.source.host).font(.caption).foregroundStyle(.secondary)
                    case .shared(let entry):
                        Text(entry.recipe.title).fontWeight(.medium)
                        if let source = entry.recipe.sourceName, !source.isEmpty {
                            Text(source).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
                if case .imported(let recipe) = row {
                    Text(isShared(recipe) ? "Imported · Shared" : "Imported · Not Shared")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
             .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var sharedCataloguePage: some View {
        let query = sharedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let searching = !query.isEmpty && query != sharedAppliedQuery
        let shared = query.isEmpty ? sharedCatalogue.catalogueRecipes : sharedMatches
        let visible: [CatalogueRow] = searching ? [] : importedMatches(query).map(CatalogueRow.imported) + shared.map(CatalogueRow.shared)
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                TextField("Search the Shared Catalogue", text: $sharedQuery)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("importer-shared-search")
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await sharedCatalogue.refresh(store: kitchen, force: true) }
                }.disabled(sharedCatalogue.isSyncing)
            }
            HStack(spacing: 8) {
                if sharedCatalogue.isSyncing { ProgressView().controlSize(.small) }
                Text(sharedCatalogue.status).font(.caption).foregroundStyle(.secondary)
            }
            if searching {
                ProgressView("Searching the Shared Catalogue")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visible.isEmpty {
                ContentUnavailableView(
                    query.isEmpty ? "No Shared Recipes Cached" : "No Matching Shared Recipes",
                    systemImage: "books.vertical",
                    description: Text(query.isEmpty ? "Import recipes from Queue, or refresh to check the shared catalogue." : "Try a recipe name or another ingredient.")
                )
            } else {
                List(Array(visible.prefix(sharedVisibleLimit))) { row in catalogueRow(row) }
                    .listStyle(.inset)
                if visible.count > sharedVisibleLimit {
                    Button("Show More") { sharedVisibleLimit += 80; sharedCatalogue.noteLinkedBrowse() }
                    Text("Showing \(min(sharedVisibleLimit, visible.count)) of \(visible.count)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }.padding(24)
    }

    private func sharedRecipeDetails(_ entry: MacApprovedCatalogueRecipe) -> some View {
        let recipe = entry.recipe
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let photo = recipe.imageURL.flatMap(URL.init(string:)) {
                    AsyncImage(url: photo) { image in
                        image.resizable().scaledToFit()
                    } placeholder: {
                        Color.secondary.opacity(0.08)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 210)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("Recipe photo")
                }
                Text(recipe.title).font(.title2.weight(.semibold))
                if let source = recipe.sourceName, !source.isEmpty { Text(source).foregroundStyle(.secondary) }
                if let total = entry.totalTime, !total.isEmpty { Text("Total Time: \(total)").font(.caption) }
                if let credit = recipe.imageAttribution, !credit.isEmpty {
                    Text(credit).font(.caption).foregroundStyle(.secondary)
                }
                Text("Ingredients").font(.headline)
                ForEach(recipe.ingredients) { item in
                    Text([item.amount, item.name].filter { !$0.isEmpty }.joined(separator: " "))
                }
                Text("Directions").font(.headline)
                ForEach(Array(recipe.instructions.enumerated()), id: \.offset) { step in
                    Text("\(step.offset + 1). \(step.element)")
                }
                if let address = recipe.sourceURL, let link = CooklangFederationPolicy.publicURL(address) {
                    if entry.linkedLocal != true {
                    Button("Queue Source for Review") {
                        harvest.appendImportURLs([link.absoluteString])
                        sharedDetail = nil
                        step = .queue
                    }.disabled(queued.contains(link.absoluteString))
                    }
                }
                Button("Done") { sharedDetail = nil }.keyboardShortcut(.cancelAction)
            }.frame(maxWidth: .infinity, alignment: .leading)
             .padding(24)
        }.frame(width: 540, height: 470)
    }

    @MainActor
    private func refreshMobileLinks() async {
        guard !checkingMobileLinks else { return }
        checkingMobileLinks = true
        defer { checkingMobileLinks = false }
        do {
            mobileLinks = try await HarvestCloudSync.pendingMobileLinks()
            mobileLinkMessage = mobileLinks.isEmpty ? "No public links are waiting." : ""
        } catch {
            mobileLinkMessage = "Couldn’t check mobile submissions. Try again."
        }
    }

    @MainActor
    private func confirmMobileLink(_ pending: HarvestCloudSync.MobileLink) async {
        guard !checkingMobileLinks, harvest.hasDeliveredMobileLink(pending.sourceURL) else { return }
        checkingMobileLinks = true
        defer { checkingMobileLinks = false }
        do {
            try await HarvestCloudSync.confirmMobileLink(pending)
            mobileLinks.removeAll { $0.id == pending.id }
            mobileLinkMessage = "Confirmed in the shared catalogue."
        } catch {
            mobileLinkMessage = "Not confirmed yet. Retry after catalogue delivery."
        }
    }

    private func recipeDetails(_ recipe: RecipeDraft) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(recipe.title).font(.title2.weight(.semibold))
                    Spacer()
                    Button("Done") { detail = nil }.keyboardShortcut(.cancelAction)
                }
                let credit = recipe.source.attribution.trimmingCharacters(in: .whitespacesAndNewlines)
                Text("Source: " + (credit.isEmpty ? recipe.source.host : credit))
                    .foregroundStyle(.secondary)
                if let source = CooklangFederationPolicy.publicURL(recipe.source.canonicalURL ?? recipe.source.url)
                    ?? CooklangFederationPolicy.publicURL(recipe.source.url) {
                    Link("View Original Recipe", destination: source)
                }
                if let summary = recipe.summary { Text(summary) }
                DisclosureGroup("Ingredients") {
                    ForEach(Array(recipe.ingredientSections.flatMap(\.items).enumerated()), id: \.offset) { _, item in
                        Text(item.raw).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                DisclosureGroup("Instructions") {
                    ForEach(Array(recipe.instructionSections.flatMap(\.steps).enumerated()), id: \.offset) { index, instruction in
                        Text("\(index + 1). \(instruction)").frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                ForEach(Array(recipe.warnings.enumerated()), id: \.offset) { _, warning in
                    Label(warning, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(recipe.standards.failedRequired) { check in
                    Label([check.label, check.detail].compactMap { $0 }.joined(separator: ": "), systemImage: "xmark.circle")
                        .font(.callout).foregroundStyle(.red)
                }
                Label(catalogueStatus(recipe),
                      systemImage: harvest.linkedShares[recipe.id]?.sharedAt != nil ? "checkmark.circle" : "clock")
                    .font(.callout).foregroundStyle(.secondary)
                if harvest.linkedShares[recipe.id].map({ $0.sharedAt == nil }) == true {
                    Button("Send Now") { harvest.publishLinkedShares() }
                }
                if let status = harvest.cloudSyncStatus {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
        }.frame(width: 560, height: 400)
    }

    private var statusFooter: some View {
        HStack {
            Text(harvest.errorMessage ?? harvest.statusMessage)
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            Spacer()
            if let summary = harvest.lastImportSummary, !working {
                Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }.padding(.horizontal, 24).padding(.vertical, 10)
    }

    private var sitesSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Recipe Sites").font(.title2.weight(.semibold))
            Text("One public HTTPS website per line. Adding sites does not start a scan.")
                .foregroundStyle(.secondary)
            TextEditor(text: $siteDraft).font(.system(.body, design: .monospaced))
                .frame(minHeight: 150).border(.quaternary)
                .accessibilityLabel("Recipe site list")
            if !siteMessage.isEmpty { Text(siteMessage).font(.callout).foregroundStyle(.secondary) }
            if !harvest.sources.isEmpty {
                Divider()
                Text("Suggested Sites").font(.headline)
                TextField("Find a built-in site", text: $suggestedSiteFilter).textFieldStyle(.roundedBorder)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(suggestedSites.prefix(20))) { site in
                            HStack {
                                Text(site.name)
                                Spacer()
                                Button("Add") {
                                    savedIDs = (ids + [site.id]).joined(separator: "\n")
                                    siteCuisineID = nil
                                    selectSite(site.id)
                                    step = .sites
                                }.accessibilityLabel("Add \(site.name)")
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 115)
            }
            HStack {
                Button("Open List…") { openSiteFile = true }.disabled(savingSites)
                Spacer()
                Button("Cancel") { showSiteSheet = false }.keyboardShortcut(.cancelAction).disabled(savingSites)
                Button("Add Sites") {
                    savingSites = true
                    Task {
                        defer { savingSites = false }
                        do {
                            let added = try await harvest.saveImporterSites(siteDraft)
                            guard let first = added.first else { siteMessage = "No valid public HTTPS websites found."; return }
                            var seen = Set<String>()
                            savedIDs = (ids + added).filter { seen.insert($0).inserted }.joined(separator: "\n")
                            siteDraft = ""
                            siteMessage = ""
                            siteCuisineID = nil
                            selectSite(first)
                            step = .sites
                            showSiteSheet = false
                        } catch { siteMessage = "Couldn’t save sites: \(error.localizedDescription)" }
                    }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(savingSites || siteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 510)
    }

    private func count(_ step: Step) -> Int {
        switch step {
        case .sites: sites.count
        case .search: searchResults.count
        case .queue: harvest.queuedURLCount + unresolvedRecipes.count + recipeInbox.queue.count
        case .shared: sharedCatalogue.catalogueRecipes.count + importedCatalogueRecipes.count
        }
    }

    private func name(_ link: DiscoveredLink) -> String {
        if let title = link.title, !title.isEmpty { return title }
        guard let url = URL(string: link.url) else { return link.url }
        let slug = url.lastPathComponent.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        return slug.isEmpty || slug == "/" ? url.host() ?? link.url : slug.capitalized
    }

    private func addDirectLinks() {
        let valid = linkDraft.components(separatedBy: .newlines).compactMap {
            CooklangFederationPolicy.publicURL($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard !valid.isEmpty else {
            harvest.errorMessage = "Enter a public HTTPS recipe link."
            return
        }
        harvest.errorMessage = nil
        harvest.appendImportURLs(valid.map(\.absoluteString))
        linkDraft = ""
    }

    private func scan(_ ids: [String], refresh: Bool) {
        harvest.browseSources(withIDs: ids, queueOnly: true, queueResults: false, forceRefresh: refresh)
    }

    private func reloadReport() {
        report = siteID.flatMap { harvest.cachedReport(for: $0) }
    }

    private func selectSite(_ id: String?) {
        guard siteID != id else { return }
        siteID = id
        categoryID = nil
        picked.removeAll()
        filter = ""
        reloadReport()
    }

    private func selectAvailableSite() {
        if let siteID, visibleSites.contains(where: { $0.id == siteID }) { return }
        selectSite(visibleSites.first?.id)
    }

    private func removeSite(_ id: String) {
        savedIDs = ids.filter { $0 != id }.joined(separator: "\n")
        selectAvailableSite()
    }
}
