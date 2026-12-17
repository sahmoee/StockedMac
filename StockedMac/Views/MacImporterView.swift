import AppKit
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
    @State private var localCatalogueRows: [MacApprovedCatalogueRecipe] = []
    @State private var privateMirror: MacPrivateCatalogueMirror.Snapshot?
    @State private var loadingPrivateMirror = !MacLinkedSourceCatalogue.isTestHost
    @State private var catalogScope: CatalogueScope = .mirror
    private var mirrorRows: [MacApprovedCatalogueRecipe] { privateMirror?.rows ?? [] }
    @State private var mirrorMatchGeneration: UUID?
    private enum CatalogueScope: String, CaseIterable, Identifiable {
        case mirror = "iMac Catalog", local = "This Mac & Online"
        var id: Self { self }
    }
    private var usesMirror: Bool { privateMirror != nil && catalogScope == .mirror }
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
    @State private var suggestedSiteSelection = Set<String>()
    @State private var siteRemovalSelection = Set<String>()
    @State private var showCategoryBatch = false
    @State private var categorySelection = Set<String>()
    @State private var categoryDraft = ""
    @State private var categoryAddStatus = ""
    @State private var showPortable = false
    @State private var showHousehold = false
    @State private var openSiteFile = false
    @State private var savingSites = false
    @State private var siteMessage = ""
    @State private var report: DiscoveryReport?
    @State private var detail: RecipeDraft?
    @State private var showBatchReview = false
    @State private var showQueueLink = false
    @State private var showQueueInbox = false
    @State private var showQueueRetries = false
    @State private var mobileLinks: [HarvestCloudSync.MobileLink] = []
    @State private var checkingMobileLinks = false
    @State private var freshCategory = ""
    @State private var freshCount = 500
    @State private var customFreshCount = ""

    private var requestedFreshCount: Int? {
        let value = freshCount == 0 ? Int(customFreshCount.trimmingCharacters(in: .whitespaces)) : freshCount
        return value.flatMap { (1...500).contains($0) ? $0 : nil }
    }
    @State private var freshMode: RecipeQueueScanMode = .previous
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
            .sheet(item: $detail) { recipe in
                ImporterQueueRecipeReview(recipe: recipe, editable: unresolvedRecipes.contains { $0.id == recipe.id })
            }
            .sheet(isPresented: $showBatchReview) { ImporterQueueBatchReview(recipes: unresolvedRecipes) }
            .sheet(isPresented: $showHousehold) { householdSheet }
            .macThemedSurface()
    }

    private var catalogueWorkspace: some View {
        siteWorkspace
            .sheet(isPresented: $showPortable) { MacRecipeInterchangeView(isExportOnly: true).macThemedSurface() }
            .sheet(item: $sharedDetail) { entry in sharedRecipeDetails(entry) }
            .task(id: sharedSearchRevision) { await updateSharedSearch() }
            .task { await refreshPrivateMirror() }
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
            .sheet(isPresented: $showCategoryBatch) { categoryBatchSheet }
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
                if item == .shared && loadingPrivateMirror && catalogScope == .mirror {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading iMac Catalog")
                } else {
                    Text("\(count(item))").monospacedDigit().foregroundStyle(.secondary)
                }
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
            suggestedSiteSelection.removeAll()
            siteRemovalSelection.removeAll()
            showSiteSheet = true
        } label: {
            Label("Manage Recipe Sites", systemImage: "list.bullet")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .buttonStyle(.borderless)
        // Opaque bar: site rows scrolled under the transparent inset and showed through the label.
        .background(.bar)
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
        case .queue:
            if harvest.isImporting {
                importerProgressPage
            } else {
                queuePage
            }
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
        .init(query: sharedQuery, generation: sharedCatalogue.catalogueGeneration, localRevision: kitchen.recipeContentRevision, importCount: harvest.recipes.count, mirrorGeneration: privateMirror?.generation, scope: usesMirror ? .mirror : .local, active: step == .shared)
    }

    private func refreshPrivateMirror() async {
        guard !MacLinkedSourceCatalogue.isTestHost, let root = MacPrivateCatalogueMirror.root else {
            loadingPrivateMirror = false
            return
        }
        while !Task.isCancelled {
            let previous = privateMirror?.generation
            let priority: TaskPriority = loadingPrivateMirror ? .userInitiated : .utility
            let operation = Task.detached(priority: priority) {
                MacPrivateCatalogueMirror.read(root: root, after: previous)
            }
            let next = await withTaskCancellationHandler { await operation.value } onCancel: { operation.cancel() }
            guard !Task.isCancelled else { return }
            if let next { privateMirror = next }
            loadingPrivateMirror = false
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private func updateSharedSearch() async {
        let query = sharedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if usesMirror, let mirror = privateMirror {
            let filtering = Task.detached(priority: .utility) {
                query.isEmpty ? [] : Self.matchingCatalogueRecipes(mirror.rows, query: query, deterministic: true)
            }
            let matched = await withTaskCancellationHandler {
                await filtering.value
            } onCancel: {
                filtering.cancel()
            }
            guard !Task.isCancelled else { return }
            mirrorMatchGeneration = mirror.generation
            sharedMatches = matched
            sharedAppliedQuery = query
            sharedVisibleLimit = 80
            return
        }
        mirrorMatchGeneration = nil
        if step == .shared {
            if query.isEmpty {
                sharedCatalogue.noteLinkedBrowse()
            } else {
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                sharedCatalogue.noteLinkedSearch(query)
            }
        }
        let remote = sharedCatalogue.catalogueRecipes
        let excluded = remote.compactMap { $0.recipe.sourceURL } + completedRecipes.flatMap {
            [$0.source.url] + ($0.source.canonicalURL.map { [$0] } ?? [])
        }
        let ids = Set(remote.map { $0.recipe.id }).union(completedRecipes.map(\.id))
        let cached = kitchen.recipes
        let filtering = Task.detached(priority: .utility) {
            let local = MacLocalCatalogueProjection.rows(cached, excludingSources: excluded, excludingIDs: ids)
            return (local, query.isEmpty ? [] : Self.matchingCatalogueRecipes(remote + local, query: query))
        }
        let (local, filtered) = await withTaskCancellationHandler {
            await filtering.value
        } onCancel: {
            filtering.cancel()
        }
        guard !Task.isCancelled else { return }
        localCatalogueRows = local
        sharedMatches = filtered
        sharedAppliedQuery = query
        sharedVisibleLimit = 80
    }

    nonisolated private static func matchingCatalogueRecipes(
        _ snapshot: [MacApprovedCatalogueRecipe], query: String, deterministic: Bool = false
    ) -> [MacApprovedCatalogueRecipe] {
        func contains(_ text: String) -> Bool {
            if deterministic {
                return text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                                  locale: Locale(identifier: "en_US_POSIX")) != nil
            }
            return text.localizedCaseInsensitiveContains(query)
        }
        // Title matches first, then source/cuisine/tags, then ingredient-only matches;
        // snapshot order within each tier. ("chili" listed Nasi Goreng before Texas Chili.)
        var titled: [MacApprovedCatalogueRecipe] = []
        var described: [MacApprovedCatalogueRecipe] = []
        var byIngredient: [MacApprovedCatalogueRecipe] = []
        for value in snapshot {
            guard !Task.isCancelled else { return [] }
            let recipe = value.recipe
            if contains(recipe.title) {
                titled.append(value)
            } else if recipe.sourceName.map(contains) == true
                || contains(recipe.cuisine)
                || recipe.tags.contains(where: contains) {
                described.append(value)
            } else if recipe.ingredients.contains(where: { contains($0.name) }) {
                byIngredient.append(value)
            }
        }
        return titled + described + byIngredient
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
                    Button("Categories…", systemImage: "folder") {
                        categorySelection = Set(chosenCategory.map { [$0.id] } ?? [])
                        categoryAddStatus = ""
                        showCategoryBatch = true
                    }
                    .disabled(chosenSite == nil || working || scanBusy)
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
                let typed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2
                let scanned = sites.contains { harvest.cacheSummary(for: $0.id) != nil }
                ContentUnavailableView(
                    typed ? "No Matching Recipes" : "Search Recipes",
                    systemImage: "magnifyingglass",
                    description: Text(!scanned
                        ? "Scan one or more recipe sites first. Search checks saved results without starting an import."
                        : typed ? "Nothing in your scanned sites matches. Try another word."
                                : "Type at least two letters to search recipes from your scanned sites.")
                )
                .frame(maxHeight: .infinity)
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

    /// Keep the live progress independent of the virtualized recipe table. Updating
    /// row accessibility while the table is resizing can enter a layout cycle.
    private var importerProgressPage: some View {
        let progress = harvest.importProgress
        return VStack(alignment: .leading, spacing: 16) {
            Text("Importing for Review").font(.headline)
            ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total))) {
                Text("\(progress.completed) of \(progress.total) checked · \(progress.succeeded) succeeded")
            }
            .accessibilityIdentifier("private-import-progress")
            Text("Recipes stay private until you choose to publish them.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(harvest.isPaused ? "Resume" : "Pause") { harvest.togglePause() }
                Button("Stop", role: .cancel) { harvest.cancelImport() }
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var queuePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                queueSummary
                queueStatus
                Divider()
                freshQueueControls
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            Divider()
            queueReviewList
        }
    }

    private var queueSummary: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { queueCounts; Spacer(minLength: 12); queueNextActions }
            VStack(alignment: .leading, spacing: 8) {
                queueCounts
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { queueNextActions }
                    VStack(alignment: .leading, spacing: 6) { queueNextActions }
                }
            }
        }
    }

    private var queueCounts: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Import and review").font(.headline)
            // Same "waiting" as Submitted recipes below: links plus dropped files and phone links.
            Text("\(harvest.queuedURLs.count + recipeInbox.queue.count + mobileLinks.count) waiting · \(unresolvedRecipes.count) not yet shared")
                .font(.caption).foregroundStyle(.secondary)
            Text("Nothing is published until you choose to publish.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var queueNextActions: some View {
        queueImportButtons
        if !unresolvedRecipes.isEmpty {
            Button("Review Batch…", systemImage: "checklist") { showBatchReview = true }
                .buttonStyle(.borderedProminent)
                .disabled(working || harvest.isPublishingLinked)
                .accessibilityIdentifier("importer-review-batch")
        }
    }

    private var inboxDisclosure: some View {
        DisclosureGroup(isExpanded: $showQueueInbox) {
            MacRecipeFolderInboxView(expandsFiles: true)
            queueMobileControls
        } label: {
            Label("Submitted recipes · \(recipeInbox.queue.count + mobileLinks.count) waiting",
                  systemImage: "tray.and.arrow.down")
        }
        .accessibilityIdentifier("importer-queue-inbox")
    }

    private var queueReviewList: some View {
        List {
            Section {
                DisclosureGroup("Add a recipe link", isExpanded: $showQueueLink) {
                    queueControls
                }
                .listRowSeparator(.hidden)
                inboxDisclosure
                    .listRowSeparator(.hidden)
            }
            if harvest.queuedURLs.isEmpty && harvest.lastFailures.isEmpty && unresolvedRecipes.isEmpty
                && mobileLinks.isEmpty && recipeInbox.queue.isEmpty {
                ContentUnavailableView("Your Queue Is Empty", systemImage: "tray", description: Text("Select recipes from Sites or paste a recipe URL here."))
                    .accessibilityIdentifier("importer-queue-empty")
            }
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
                Section {
                    DisclosureGroup("Needs a Retry · \(harvest.lastFailures.count)", isExpanded: $showQueueRetries) {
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
            }
            if !unresolvedRecipes.isEmpty {
                Section("Not in the Shared Catalogue Yet") {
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
            if harvest.canUndoQueueChange {
                Button("Undo Queue Change") { harvest.undoQueueChange() }
            }
        }
        .listStyle(.inset)
        .buttonStyle(.borderless)
        .padding(.horizontal, 24)
        .frame(minHeight: 0, maxHeight: .infinity)
    }

    private var freshQueueControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Find New Recipes").font(.headline)
            ViewThatFits(in: .horizontal) {
                HStack { freshQueueOptions }
                VStack(alignment: .leading, spacing: 6) { freshQueueOptions }
            }
            Text(freshMode.usesHistory
                 ? "Use unadded recipes from saved scans without visiting sites again."
                 : "Scan matching sites now. Already-added recipes are skipped.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var freshQueueOptions: some View {
        Picker("Source", selection: $freshMode) {
            ForEach(RecipeQueueScanMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
        }
        .disabled(harvest.isDiscovering)
        Picker("Category", selection: $freshCategory) {
            Text("Any Category").tag("")
            ForEach(RecipeBrowseTaxonomy.groupOrder, id: \.self) { group in
                Section(group) {
                    ForEach(RecipeBrowseTaxonomy.categories(in: group)) { category in
                        Text(category.name).tag(category.id)
                    }
                }
            }
        }
        Picker("Recipes", selection: $freshCount) {
            ForEach(RecipeQueueScanMode.sizes, id: \.self) { count in
                Text("\(count)").tag(count)
            }
            Text("Custom").tag(0)
        }
        if freshCount == 0 {
            TextField("1–500", text: $customFreshCount)
                .textFieldStyle(.roundedBorder)
                .frame(width: 75)
                .accessibilityLabel("Custom recipe count")
                .accessibilityIdentifier("private-import-custom-count")
        }
        if harvest.isDiscovering {
            Button("Stop", role: .cancel) { harvest.cancelDiscovery() }
        } else {
            Button(freshMode.usesHistory ? "Queue Recipes" : "Scan & Queue",
                   systemImage: freshMode.usesHistory ? "tray.and.arrow.down" : "magnifyingglass") {
                guard let requestedFreshCount else { return }
                harvest.queueFreshCategory(RecipeBrowseTaxonomy.byID[freshCategory], limit: requestedFreshCount, mode: freshMode)
            }
            .buttonStyle(.bordered)
            .disabled(working || requestedFreshCount == nil)
            if freshMode.usesHistory {
                Button("Import for Review", systemImage: "arrow.down.circle") {
                    guard let requestedFreshCount else { return }
                    harvest.queueFreshCategory(RecipeBrowseTaxonomy.byID[freshCategory], limit: requestedFreshCount,
                                               mode: .previous, importForReview: true)
                }
                .buttonStyle(.borderedProminent)
                .disabled(working || requestedFreshCount == nil)
                .accessibilityIdentifier("import-previous-for-review")
            }
        }
    }

    private var queueControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    queueURLField.frame(minWidth: 200)
                    queueAddButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    queueURLField
                    queueAddButton
                }
            }

        }
        .padding(.vertical, 8)
    }

    @ViewBuilder private var queueStatus: some View {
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
                    .fixedSize(horizontal: false, vertical: true)
            }
    }

    private var queueURLField: some View {
        TextField("Paste a recipe URL", text: $linkDraft)
            .textFieldStyle(.roundedBorder)
            .onSubmit(addDirectLinks)
    }

    private var queueAddButton: some View {
        Button("Add to Queue") { addDirectLinks() }
            .disabled(linkDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @ViewBuilder private var queueImportButtons: some View {
        if harvest.isImporting || harvest.isBulkVerifying {
            Button("Stop", role: .cancel) {
                if harvest.isImporting { harvest.cancelImport() } else { harvest.cancelBulkVerify() }
            }
            Button(harvest.isPaused ? "Resume" : "Pause") { harvest.togglePause() }
        }
        Button("Import Waiting Recipes", systemImage: "arrow.down.circle") {
            harvest.importForReviewBatch()
        }
        .buttonStyle(.bordered)
        .disabled(harvest.importerShareBatchHost == nil || working)
    }

    private var queueMobileControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("Check iPhone and iPad Imports", systemImage: "iphone.and.arrow.forward") {
                    Task { await refreshMobileLinks() }
                }
                .disabled(checkingMobileLinks)
                if !mobileLinkMessage.isEmpty {
                    Text(mobileLinkMessage).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Imports that are not in the shared catalogue yet: waiting to send, or not a complete recipe.
    private var unresolvedRecipes: [RecipeDraft] {
        harvest.unresolvedImporterRecipes
    }

    private func catalogueStatus(_ recipe: RecipeDraft) -> String {
        if let linked = harvest.linkedShares[recipe.id] {
            return linked.sharedAt == nil ? "Ready for review before sharing." : "In the shared catalogue."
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
        let localRevision: UInt64
        let importCount: Int
        let mirrorGeneration: UUID?
        let scope: CatalogueScope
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
        let urls = Set(entries.compactMap { MacLocalCatalogueProjection.sourceIdentity($0.recipe.sourceURL) })
        return completedRecipes.filter { recipe in
            if let id = harvest.linkedShares[recipe.id]?.catalogueID, ids.contains(id) { return false }
            return ![recipe.source.url, recipe.source.canonicalURL].compactMap { MacLocalCatalogueProjection.sourceIdentity($0) }.contains(where: urls.contains)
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
                        // Decoded here too: titles imported before the shared decoder kept raw entities.
                        Text(recipe.title.htmlEntitiesDecoded).fontWeight(.medium)
                        Text(recipe.source.host).font(.caption).foregroundStyle(.secondary)
                    case .shared(let entry):
                        Text(entry.recipe.title.htmlEntitiesDecoded).fontWeight(.medium)
                        if let source = entry.recipe.sourceName, !source.isEmpty {
                            Text(source).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
                if case .shared(let entry) = row, entry.catalogueID.hasPrefix("mirror-") {
                    Text("Private Mac Mirror").font(.caption).foregroundStyle(.secondary)
                } else if case .shared(let entry) = row, entry.catalogueID.hasPrefix("cached-") {
                    Text("On This Mac").font(.caption).foregroundStyle(.secondary)
                } else if case .imported(let recipe) = row {
                    Text(isShared(recipe) ? "Imported · Shared" : "Imported · Not Shared")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
             .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var sharedCataloguePage: some View {
        let query = sharedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let waitingForMirror = usesMirror && !query.isEmpty && mirrorMatchGeneration != privateMirror?.generation
        let resolving = (loadingPrivateMirror && catalogScope == .mirror) || waitingForMirror
        let searching = resolving || (!query.isEmpty && (query != sharedAppliedQuery || (!usesMirror && mirrorMatchGeneration != nil)))
        let shared = query.isEmpty ? (usesMirror ? mirrorRows : sharedCatalogue.catalogueRecipes + localCatalogueRows) : sharedMatches
        let imported = searching || usesMirror ? [] : importedMatches(query)
        let total = searching ? 0 : imported.count + shared.count
        let remaining = max(0, sharedVisibleLimit - imported.count)
        let visible = imported.prefix(sharedVisibleLimit).map(CatalogueRow.imported)
            + shared.prefix(remaining).map(CatalogueRow.shared)
        return VStack(alignment: .leading, spacing: 14) {
            if privateMirror != nil {
                Picker("Catalogue source", selection: $catalogScope) {
                    ForEach(CatalogueScope.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
            }
            HStack {
                TextField(usesMirror ? "Search the iMac Catalog" : "Search This Mac & Online", text: $sharedQuery)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("importer-shared-search")
                if !usesMirror {
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task { await sharedCatalogue.refresh(store: kitchen, force: true) }
                    }.disabled(sharedCatalogue.isSyncing)
                }
            }
            HStack(spacing: 8) {
                if usesMirror {
                    Text("Private · Read-only · \(mirrorRows.count) recipes").font(.caption).foregroundStyle(.secondary)
                } else {
                    if sharedCatalogue.isSyncing { ProgressView().controlSize(.small) }
                    Text(sharedCatalogue.status).font(.caption).foregroundStyle(.secondary)
                }
            }
            if searching {
                ProgressView(resolving ? "Loading iMac Catalog" : "Searching the Shared Catalogue")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visible.isEmpty {
                ContentUnavailableView(
                    query.isEmpty ? "No Shared Recipes Cached" : "No Matching Shared Recipes",
                    systemImage: "books.vertical",
                    description: Text(query.isEmpty ? "Import recipes from Queue, or refresh to check the shared catalogue." : "Try a recipe name or another ingredient.")
                )
            } else {
                List(visible) { row in catalogueRow(row) }
                    .listStyle(.inset)
                if total > sharedVisibleLimit {
                    Button("Show More") { sharedVisibleLimit += 80; if !usesMirror { sharedCatalogue.noteLinkedBrowse() } }
                    Text("Showing \(visible.count) of \(total)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }.padding(24)
    }

    private func sharedRecipeDetails(_ entry: MacApprovedCatalogueRecipe) -> some View {
        let recipe = entry.recipe
        // Done is pinned below the scroll view; inside it, long recipes hid it at the very bottom.
        return VStack(spacing: 0) { ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let photo = recipe.imageURL.flatMap({ raw in
                    entry.catalogueID.hasPrefix("cached-") ? CooklangFederationPolicy.publicURL(raw) : URL(string: raw)
                }), entry.catalogueID.hasPrefix("mirror-"), photo.isFileURL {
                    PrivateMirrorRecipePhoto(url: photo)
                } else if let photo = recipe.imageURL.flatMap({ raw in
                    entry.catalogueID.hasPrefix("cached-") || entry.catalogueID.hasPrefix("mirror-")
                        ? CooklangFederationPolicy.publicURL(raw) : URL(string: raw)
                }) {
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
                Text(recipe.title.htmlEntitiesDecoded).font(.title2.weight(.semibold))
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
            }.frame(maxWidth: .infinity, alignment: .leading)
             .padding(24)
        }
            Divider()
            HStack {
                Spacer()
                Button("Done") { sharedDetail = nil }.keyboardShortcut(.cancelAction)
            }.padding(12)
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

    private func selectionBinding(_ selection: Binding<Set<String>>, id: String) -> Binding<Bool> {
        Binding(get: { selection.wrappedValue.contains(id) }, set: { selected in
            var values = selection.wrappedValue
            if selected { values.insert(id) } else { values.remove(id) }
            selection.wrappedValue = values
        })
    }

    private var categoryBatchSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recipe Categories").font(.title2.weight(.semibold))
            Text("Scan just the selected category pages, or queue recipes from their saved scans. Nothing is published.")
                .foregroundStyle(.secondary)
            if let site = chosenSite {
                HStack {
                    TextField("Paste category URLs from \(site.name), one per line", text: $categoryDraft, axis: .vertical)
                        .lineLimit(1...4).textFieldStyle(.roundedBorder)
                    Button("Add Categories") {
                        let before = Set(categories.map(\.id))
                        let result = harvest.addImporterCategories(from: categoryDraft, for: site)
                        let newIDs = Set(categories.map(\.id)).subtracting(before)
                        categorySelection.formUnion(newIDs)
                        categoryAddStatus = result
                        if !newIDs.isEmpty { categoryDraft = "" }
                    }
                    .disabled(working || scanBusy || categoryDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("importer-add-category-urls")
                }
                if !categoryAddStatus.isEmpty {
                    Text(categoryAddStatus).font(.caption).foregroundStyle(.secondary)
                }
            }
            List(categories) { category in
                Toggle(category.name, isOn: selectionBinding($categorySelection, id: category.id))
                    .toggleStyle(.checkbox)
            }.frame(minHeight: 220)
            HStack {
                Button("Select All") { categorySelection = Set(categories.map(\.id)) }
                Button("Clear Selection") { categorySelection.removeAll() }.disabled(categorySelection.isEmpty)
                Spacer()
                Button("Close") { showCategoryBatch = false }.keyboardShortcut(.cancelAction)
            }
            HStack {
                let selected = categories.filter { categorySelection.contains($0.id) }
                Spacer()
                Button("Queue Saved Recipes") {
                    harvest.appendImportURLs(selected.flatMap { harvest.cachedRecipes(for: $0) })
                    showCategoryBatch = false
                }
                .disabled(working || scanBusy || !selected.contains { !harvest.cachedRecipes(for: $0).isEmpty })
                Button("Scan & Queue", systemImage: "magnifyingglass") {
                    harvest.scanImporterCategories(selected)
                    showCategoryBatch = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(working || scanBusy || selected.isEmpty || selected.count > 25)
            }
            Text("Scan up to 25 categories at a time.").font(.caption).foregroundStyle(.secondary)
        }.padding(24).frame(width: 540)
    }

    private var sitesSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Manage Recipe Sites").font(.title2.weight(.semibold))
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
                        ForEach(suggestedSites) { site in
                            Toggle(site.name, isOn: selectionBinding($suggestedSiteSelection, id: site.id))
                                .toggleStyle(.checkbox)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 115)
                HStack {
                    Button("Select Matching Sites") { suggestedSiteSelection.formUnion(suggestedSites.map(\.id)) }
                        .disabled(suggestedSites.isEmpty)
                    Spacer()
                    Button("Add \(suggestedSiteSelection.count) Selected") {
                        let selected = harvest.sources.filter { suggestedSiteSelection.contains($0.id) }.map(\.id)
                        var seen = Set<String>()
                        savedIDs = (ids + selected).filter { seen.insert($0).inserted }.joined(separator: "\n")
                        suggestedSiteSelection.removeAll()
                        siteCuisineID = nil
                        selectAvailableSite()
                    }.disabled(suggestedSiteSelection.isEmpty)
                }
            }
            if !sites.isEmpty {
                Divider()
                Text("Your Sites").font(.headline)
                Text("Removing sites here keeps their recipes and saved scans.").font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(sites) { site in
                            Toggle(site.name, isOn: selectionBinding($siteRemovalSelection, id: site.id))
                                .toggleStyle(.checkbox)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 95)
                HStack {
                    Button("Select All Saved Sites") { siteRemovalSelection = Set(ids) }
                    Spacer()
                    Button("Remove \(siteRemovalSelection.count) Selected", role: .destructive) {
                        savedIDs = ids.filter { !siteRemovalSelection.contains($0) }.joined(separator: "\n")
                        siteRemovalSelection.removeAll()
                        selectAvailableSite()
                    }.disabled(siteRemovalSelection.isEmpty)
                }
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
        case .queue: harvest.importerQueueCount(inboxFileCount: recipeInbox.queue.count)
        case .shared: usesMirror ? mirrorRows.count : sharedCatalogue.catalogueRecipes.count + importedCatalogueRecipes.count + localCatalogueRows.count
        }
    }

    private func name(_ link: DiscoveredLink) -> String {
        if let title = link.title, !title.isEmpty { return title.htmlEntitiesDecoded }
        guard let url = URL(string: link.url) else { return link.url }
        // Drop page extensions so "sweet-heat-chili.html" reads "Sweet Heat Chili", not "… Chili.Html".
        let page = ["html", "htm", "php", "aspx", "asp"].contains(url.pathExtension.lowercased())
            ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
        let slug = page.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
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


private struct PrivateMirrorRecipePhoto: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFit() }
            else { Color.secondary.opacity(0.08) }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 210)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityLabel("Recipe photo")
        .task(id: url) {
            image = nil
            guard let root = MacPrivateCatalogueMirror.root else { return }
            let data = await Task.detached(priority: .utility) { MacPrivateCatalogueMirror.photoBytes(url, root: root) }.value
            guard !Task.isCancelled, let data else { return }
            image = NSImage(data: data)
        }
    }
}

    
private struct ImporterQueueRecipeReview: View {
    @Environment(HarvestModel.self) private var harvest
    @Environment(\.dismiss) private var dismiss
    @State private var draft: RecipeDraft
    @State private var dirty = false
    @State private var saving = false
    @State private var photoVerified = false
    @State private var showPublish = false
    @State private var permission = ""
    @State private var confirmed = false
    @State private var message = ""
    let editable: Bool

    init(recipe: RecipeDraft, editable: Bool) {
        _draft = State(initialValue: recipe)
        self.editable = editable
    }

    private var canShare: Bool {
        editable && !dirty && !saving && !harvest.isPublishingLinked && photoVerified
            && draft.reviewState != .rejected && draft.standards.requiredPassed
            && !harvest.isCloudSyncing && harvest.importerShares[draft.id]?.sharedAt == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(editable ? "Review Recipe" : "Recipe Details").font(.headline)
                Spacer()
                Button(dirty ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let path = draft.image?.localPath, let photo = NSImage(contentsOfFile: path) {
                        Image(nsImage: photo).resizable().scaledToFit().frame(maxHeight: 250)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .accessibilityLabel("Recipe photo")
                    } else {
                        Label("No recipe photo available", systemImage: "photo").foregroundStyle(.secondary)
                    }
                    if editable {
                        TextField("Recipe title", text: $draft.title)
                            .font(.title2.weight(.semibold)).onChange(of: draft.title) { _, _ in dirty = true }
                    } else { Text(draft.title).font(.title2.weight(.semibold)) }
                    if let summary = draft.summary, !summary.isEmpty { Text(summary) }
                    let timing = draft.times.normalized()
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 14) { recipeFacts(timing) }
                        VStack(alignment: .leading, spacing: 4) { recipeFacts(timing) }
                    }.font(.callout).foregroundStyle(.secondary)
                    let credit = draft.source.attribution.trimmingCharacters(in: .whitespacesAndNewlines)
                    Text(credit.isEmpty ? draft.source.host : credit).foregroundStyle(.secondary)
                    if let source = CooklangFederationPolicy.publicURL(draft.source.canonicalURL ?? draft.source.url)
                        ?? CooklangFederationPolicy.publicURL(draft.source.url) {
                        Link("View Original Recipe", destination: source)
                    }
                    Text("Ingredients").font(.headline)
                    if draft.ingredientSections.flatMap(\.items).isEmpty {
                        Text("No ingredients").foregroundStyle(.secondary)
                    }
                    ForEach(draft.ingredientSections.indices, id: \.self) { section in
                        VStack(alignment: .leading, spacing: 6) {
                            if let label = draft.ingredientSections[section].name, !label.isEmpty {
                                Text(label).font(.subheadline.weight(.semibold))
                            }
                            ForEach(draft.ingredientSections[section].items.indices, id: \.self) { index in
                                ingredientRow(section: section, index: index)
                            }
                        }
                    }
                    if editable {
                        Button("Add Ingredient", systemImage: "plus") {
                            if draft.ingredientSections.isEmpty { draft.ingredientSections.append(.init(name: nil, items: [])) }
                            draft.ingredientSections[0].items.append(.init(raw: ""))
                            dirty = true
                        }
                    }
                    Text("Instructions").font(.headline)
                    ForEach(Array(draft.instructionSections.flatMap(\.steps).enumerated()), id: \.offset) { i, step in
                        Text("\(i + 1). \(step)").fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(draft.standards.failedRequired) { check in
                        Label([check.label, check.detail].compactMap { $0 }.joined(separator: ": "),
                              systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                    }
                    if editable && !photoVerified {
                        Label("A verified photo is required to share.", systemImage: "photo")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(draft.warnings.enumerated()), id: \.offset) { _, warning in
                        Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }
            if editable {
                Divider()
                HStack {
                    Text(message.isEmpty ? (harvest.cloudSyncStatus ?? "") : message)
                        .foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Publish Full Recipe…") { showPublish = true }
                        .disabled(!canShare)
                    Button("Save Changes") { save() }.buttonStyle(.borderedProminent)
                        .disabled(!dirty || saving || harvest.isPublishingLinked)
                }.padding(16)
            }
        }
        .frame(minWidth: 550, idealWidth: 630, minHeight: 430, idealHeight: 640)
        .sheet(isPresented: $showPublish) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Publish to Shared Catalogue").font(.headline)
                Text("Everyone using Stocked can see the full recipe and photo, credited to its source.")
                HStack {
                    Spacer()
                    Button("Cancel") { showPublish = false }
                    Button("Publish") {
                        let reviewed = draft
                        let reference = permission
                        showPublish = false
                        confirmed = false
                        Task {
                            message = await harvest.publishReviewedQueue([reviewed], rightsReference: reference, rightsConfirmed: true)
                        }
                    }.buttonStyle(.borderedProminent)
                        .disabled(!canShare)
                }
            }.padding(24).frame(width: 450)
        }
        .task(id: draft.image?.localPath) {
            let copy = draft
            photoVerified = await Task.detached(priority: .utility) { HarvestCloudSync.verifiesLinkedPhoto(copy) }.value
        }
    }

    @ViewBuilder private func recipeFacts(_ timing: RecipeTimes) -> some View {
        if let yield = draft.yield?.nilIfBlank {
            Label(yield, systemImage: "person.2")
        } else if let servings = draft.servings, servings.isFinite, servings > 0 {
            Label("Serves \(servings.formatted())", systemImage: "person.2")
        }
        if let prep = timing.prepMinutes, prep > 0 { Text("Prep \(prep) min") }
        if let cook = timing.cookMinutes, cook > 0 { Text("Cook \(cook) min") }
        if let total = timing.totalMinutes, total > 0 { Label("\(total) min total", systemImage: "clock") }
    }

    @ViewBuilder private func ingredientRow(section: Int, index: Int) -> some View {
        let item = draft.ingredientSections[section].items[index]
        if editable {
            HStack {
                TextField("Quantity", text: field(section, index, quantity: true)).frame(width: 105)
                    .accessibilityLabel("Ingredient \(index + 1) quantity")
                TextField("Ingredient", text: field(section, index, quantity: false))
                    .accessibilityLabel("Ingredient \(index + 1) name")
                Button("Remove Ingredient \(index + 1)", systemImage: "minus.circle") {
                    draft.ingredientSections[section].items.remove(at: index)
                    dirty = true
                }.labelStyle(.iconOnly).buttonStyle(.borderless)
            }
        } else { Text(item.raw).fixedSize(horizontal: false, vertical: true) }
    }

    private func field(_ section: Int, _ index: Int, quantity: Bool) -> Binding<String> {
        Binding {
            guard draft.ingredientSections.indices.contains(section),
                  draft.ingredientSections[section].items.indices.contains(index) else { return "" }
            let item = IngredientParser().parseItem(draft.ingredientSections[section].items[index])
            if !quantity { return item.name ?? item.raw }
            let value = item.quantityText ?? item.quantity.map { String($0) } ?? ""
            let unit = item.unit ?? ""
            if unit.isEmpty || value.localizedCaseInsensitiveContains(unit) { return value }
            return [value, unit].filter { !$0.isEmpty }.joined(separator: " ")
        } set: { input in
            guard draft.ingredientSections.indices.contains(section),
                  draft.ingredientSections[section].items.indices.contains(index) else { return }
            var item = IngredientParser().parseItem(draft.ingredientSections[section].items[index])
            if quantity {
                item.name = item.name ?? item.raw
                item.quantityText = input.nilIfBlank
                item.quantity = nil
                item.unit = nil
            } else { item.name = input }
            let amount = item.quantityText ?? item.quantity.map { String($0) }
            let unit = item.unit.flatMap { u in amount?.localizedCaseInsensitiveContains(u) == true ? nil : u }
            item.raw = [amount, unit, item.name].compactMap { $0?.nilIfBlank }.joined(separator: " ")
            if let prep = item.preparation?.nilIfBlank { item.raw += ", " + prep }
            if let notes = item.notes?.nilIfBlank { item.raw += " (" + notes + ")" }
            draft.ingredientSections[section].items[index] = item
            dirty = true
        }
    }

    private func save() {
        saving = true
        let edited = draft
        Task {
            defer { saving = false }
            do {
                draft = try await harvest.saveQueueReview(edited)
                // onChange of the title may run next render if cleaning changed it.
                await Task.yield()
                dirty = false
                message = "Changes saved."
            } catch { message = error.localizedDescription }
        }
    }
}

private struct ImporterQueueBatchReview: View {
    @Environment(HarvestModel.self) private var harvest
    @Environment(\.dismiss) private var dismiss
    let recipes: [RecipeDraft]
    @State private var eligible = Set<UUID>()
    @State private var selected = Set<UUID>()
    @State private var checked = false
    @State private var permission = ""
    @State private var confirmed = false
    @State private var working = false
    @State private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review for Shared Catalogue").font(.title2.weight(.semibold))
            Text("Publish complete recipes with ingredients, quantities, instructions, and photos for anyone using Stocked. Nothing goes to My Recipes.")
                .foregroundStyle(.secondary)
            if !checked { ProgressView("Checking \(recipes.count) recipes…") }
            if let result { Text(result).foregroundStyle(.secondary).accessibilityAddTraits(.updatesFrequently) }
            List(recipes) { recipe in
                HStack {
                    Text(recipe.title).lineLimit(2)
                    Spacer()
                    if checked {
                        if harvest.importerShares[recipe.id]?.sharedAt != nil {
                            Text("Published").font(.caption).foregroundStyle(.secondary)
                        } else if eligible.contains(recipe.id) {
                            Toggle("Include \(recipe.title)", isOn: Binding(get: { selected.contains(recipe.id) }, set: {
                                if $0 { selected.insert(recipe.id) } else { selected.remove(recipe.id) }
                                confirmed = false
                            })).labelsHidden().accessibilityLabel("Include \(recipe.title)").disabled(working)
                        } else {
                            Text("Needs complete recipe and verified photo").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }.listStyle(.inset)
            HStack {
                Spacer()
                Button(result == nil ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
                Button(working ? "Publishing…" : "Publish \(selected.count) to Shared Catalogue") {
                    let candidates = recipes.filter { selected.contains($0.id) }
                    let reference = permission
                    working = true
                    Task {
                        defer { working = false }
                        result = await harvest.publishReviewedQueue(candidates, rightsReference: reference, rightsConfirmed: true)
                        selected = Set(selected.filter { harvest.importerShares[$0]?.sharedAt == nil })
                        confirmed = false
                    }
                }.buttonStyle(.borderedProminent)
                    .disabled(!checked || selected.isEmpty || working || harvest.isCloudSyncing)
            }
        }.padding(20).frame(minWidth: 640, minHeight: 475)
            .interactiveDismissDisabled(working)
            .task {
                let candidates = recipes.filter { $0.reviewState != .rejected && $0.standards.requiredPassed }
                let scan = Task.detached(priority: .utility) {
                    Set(candidates.filter { !Task.isCancelled && HarvestCloudSync.verifiesLinkedPhoto($0) }.map(\.id))
                }
                let ready = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
                guard !Task.isCancelled else { return }
                eligible = ready
                selected = ready
                checked = true
            }
    }
}
