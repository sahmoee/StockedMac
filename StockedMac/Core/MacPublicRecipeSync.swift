import Foundation
import CryptoKit
import Observation

/// The shared catalogue is a read-only mirror, not part of the Mac's household or
/// saved recipes. Old local/legacy rows are left untouched and never presented here.
@MainActor @Observable
final class MacPublicRecipeSync {
    static let shared = MacPublicRecipeSync(linked: .shared)
    private(set) var isSyncing = false
    private(set) var status = "Shared catalogue not yet refreshed"
    private(set) var lastCompleteCount: Int?
    private(set) var lastCompletedAt: Date?
    private(set) var pagesLoaded = 0
    private(set) var rejectedCount = 0
    private(set) var catalogueRecipes: [MacApprovedCatalogueRecipe] = []
    private(set) var catalogueSourceIdentities: Set<String> = []
    /// Cheap observation trigger for consumers with their own search/display index.
    private(set) var catalogueGeneration = 0
    private struct VisibleKey: Equatable {
        let committed: Bool
        let revision: String?
        let count: Int
        let linkedGeneration: Int
    }
    /// Linked rows completed on this Mac from the publisher page (separate local store).
    @ObservationIgnored private let linked: MacLinkedSourceCatalogue?
    @ObservationIgnored private var linkedGeneration = 0
    @ObservationIgnored private var visibleKey: VisibleKey?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var restoreTask: Task<MacApprovedCatalogueCache?, Never>?
    @ObservationIgnored private var cache = MacApprovedCatalogueCache()
    @ObservationIgnored private let cacheURL: URL?
    @ObservationIgnored private let fetch: @Sendable (URLRequest) async throws -> Data
    @ObservationIgnored private let pageDelay: Duration

    init(cacheURL: URL? = MacApprovedCatalogueTransport.defaultCacheURL,
         pageDelay: Duration = .milliseconds(750),
         fetch: @escaping @Sendable (URLRequest) async throws -> Data = { try await MacApprovedCatalogueTransport.read($0) },
         linked: MacLinkedSourceCatalogue? = nil) {
        self.linked = linked
        self.cacheURL = cacheURL
        self.pageDelay = pageDelay
        self.fetch = fetch
        linked?.onChange = { [weak self] in
            guard let self else { return }
            self.linkedGeneration &+= 1
            self.showSnapshot()
        }
    }

    func start(store _: MacKitchenStore) {
        guard loop == nil else { return }
        linked?.startBackgroundFill()
        loop = Task { [weak self] in
            await self?.restoreIfNeeded()
            await self?.linked?.reload()
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshCatalogue(maxPages: 4, force: false)
                do {
                    try await Task.sleep(for: .seconds(self.cache.pending == nil ? 900 : 30))
                } catch { return }
            }
        }
    }

    /// A Shared Catalogue search may complete a couple of matching linked rows on this Mac.
    func noteLinkedSearch(_ query: String) { linked?.noteSearch(query) }
    /// Browsing the Shared Catalogue may complete a few more linked rows on this Mac.
    func noteLinkedBrowse() { linked?.noteBrowse() }

    // Retain the callers' existing API, but never read or mutate their private store.
    func refresh(store _: MacKitchenStore, maxPages: Int = 4, force: Bool = false) async {
        await refreshCatalogue(maxPages: maxPages, force: force)
    }

    private func restoreIfNeeded() async {
        guard !loaded else { return }
        guard let cacheURL else { loaded = true; return }
        if restoreTask == nil {
            restoreTask = Task.detached(priority: .utility) {
                MacApprovedCatalogueCache.read(from: cacheURL)
            }
        }
        let cached = await restoreTask?.value
        guard !loaded else { return }
        loaded = true
        restoreTask = nil
        if let cached { cache = cached; showSnapshot() }
    }

    private func showSnapshot() {
        let rows = cache.committed?.rows ?? cache.pending?.rows ?? [:]
        let key = VisibleKey(committed: cache.committed != nil,
                             revision: cache.committed?.revision ?? cache.pending?.revision,
                             count: rows.count, linkedGeneration: linkedGeneration)
        if key != visibleKey {
            visibleKey = key
            // An approved original always wins over a locally completed linked row.
            let completed = (linked?.completed ?? []).filter { rows[$0.catalogueID] == nil }
            catalogueRecipes = (Array(rows.values) + completed).sorted { $0.catalogueID < $1.catalogueID }
            catalogueSourceIdentities = Set(catalogueRecipes.compactMap {
                MacLocalCatalogueProjection.sourceIdentity($0.recipe.sourceURL)
            })
            catalogueGeneration &+= 1
        }
        lastCompleteCount = cache.committed?.rows.count
        lastCompletedAt = cache.committed?.finishedAt
        if cache.pending == nil, cache.committed != nil {
            status = "\(rows.count) approved recipes · catalogue up to date"
        } else if let pending = cache.pending {
            status = "\(pending.rows.count) approved recipes checked · more updates scheduled"
        }
    }

    private func page(after cursor: String?) async throws -> MacApprovedCataloguePage {
        let request = try MacApprovedCatalogueTransport.request(after: cursor)
        let data = try await fetch(request)
        return try await Task.detached(priority: .utility) {
            try MacApprovedCataloguePage.decode(data, after: cursor)
        }.value
    }

    private func saveCache() async throws {
        guard let cacheURL else { return }
        let snapshot = cache
        try await Task.detached(priority: .utility) {
            try snapshot.write(to: cacheURL)
        }.value
    }

    private func refreshCatalogue(maxPages: Int, force: Bool) async {
        await restoreIfNeeded()
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }
        pagesLoaded = 0
        rejectedCount = 0
        var changed = false
        do {
            let head = try await page(after: nil)
            // Any valid tombstone removes an already-visible cache row immediately,
            // even if another page fails before the new snapshot can commit.
            changed = cache.withdraw(head.withdrawn) || changed
            await linked?.observe(withdrawn: head.withdrawn, approvedIDs: head.entries.map(\.catalogueID))
            if changed { showSnapshot() }
            if cache.committed?.revision == head.revision,
               cache.committed != nil, cache.pending == nil, !force {
                if changed { try await saveCache() }
                showSnapshot()
                return
            }
            let resume = cache.pending?.revision == head.revision && cache.pending != nil && !force
            if !resume {
                cache.pending = MacApprovedCatalogueCache.Walk(revision: head.revision)
                changed = true
            }
            let budget = min(16, max(1, maxPages))
            for _ in 0..<budget {
                try Task.checkCancellation()
                guard let walk = cache.pending else { break }
                let next = if let cursor = walk.cursor { try await page(after: cursor) } else { head }
                pagesLoaded += 1
                changed = cache.withdraw(next.withdrawn) || changed
                await linked?.observe(withdrawn: next.withdrawn, approvedIDs: next.entries.map(\.catalogueID))
                if changed, !next.withdrawn.isEmpty { showSnapshot() }
                guard next.revision == walk.revision else {
                    cache.pending = nil
                    changed = true
                    throw URLError(.cannotDecodeContentData)
                }
                try cache.accept(next)
                changed = true
                if cache.pending == nil { break }
                try await Task.sleep(for: pageDelay)
            }
            if changed { try await saveCache() }
            linked?.refreshIfStale()
            showSnapshot()
        } catch {
            // A failed page never replaces the committed snapshot, but successfully
            // parsed withdrawals and resumable progress must survive a restart.
            if changed { try? await saveCache() }
            showSnapshot()
            status = "Catalogue refresh incomplete · keeping the last available recipes"
        }
    }
}

nonisolated struct MacApprovedCatalogueRecipe: Identifiable, Codable, Sendable {
    let catalogueID: String
    let recipe: UserRecipe
    let totalTime: String?
    /// True for a linked row completed on this Mac; never cached, queued or shared.
    var linkedLocal: Bool? = nil
    var id: String { catalogueID }
}

/// Local cache entries are display-only and do not imply server approval.
nonisolated enum MacLocalCatalogueProjection {
    static func sourceIdentity(_ raw: String?) -> String? {
        guard let raw, let url = CooklangFederationPolicy.publicURL(raw),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = parts.scheme?.lowercased()
        if let host = parts.host?.lowercased() {
            parts.host = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        if parts.port == 443 { parts.port = nil }
        parts.fragment = nil
        parts.queryItems = parts.queryItems?.filter {
            let name = $0.name.lowercased()
            return !name.hasPrefix("utm_") && !["fbclid", "gclid", "ref"].contains(name)
        }
        if parts.queryItems?.isEmpty == true { parts.queryItems = nil }
        if parts.path.count > 1 && parts.path.hasSuffix("/") { parts.path.removeLast() }
        return parts.string
    }

    static func rows(_ recipes: [UserRecipe], excludingSources: [String], excludingIDs: Set<UUID>, prefix: String = "cached-") -> [MacApprovedCatalogueRecipe] {
        var seenURLs = Set(excludingSources.compactMap(sourceIdentity))
        var seenIDs = excludingIDs
        var result: [MacApprovedCatalogueRecipe] = []
        // The same cache yields the same representative irrespective of order on disk.
        for recipe in recipes.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            guard !Task.isCancelled else { return [] }
            guard !recipe.belongsToMyCollection, recipe.portableSource == nil,
                  !recipe.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !recipe.ingredients.isEmpty, !recipe.instructions.isEmpty,
                  let url = sourceIdentity(recipe.sourceURL),
                  !seenIDs.contains(recipe.id), !seenURLs.contains(url) else { continue }
            seenIDs.insert(recipe.id)
            seenURLs.insert(url)
            result.append(.init(catalogueID: prefix + recipe.id.uuidString, recipe: recipe, totalTime: nil, linkedLocal: true))
        }
        return result
    }
}

/// Verified immutable generation staged by the private companion transport. Not
/// a kitchen or importer store: no saves, publication, or live-file replacement.
nonisolated enum MacPrivateCatalogueMirror {
    struct Snapshot: Sendable {
        let generation: UUID
        let recipes: [UserRecipe]
        let rows: [MacApprovedCatalogueRecipe]

        init(generation: UUID, recipes: [UserRecipe]) {
            self.generation = generation
            self.recipes = recipes
            self.rows = MacLocalCatalogueProjection.rows(recipes, excludingSources: [], excludingIDs: [], prefix: "mirror-")
        }
    }
    private struct Manifest: Decodable {
        let schemaVersion: Int
        let generation: String
        let recipesSHA256: String
        let harvestSHA256: String
    }

    static var root: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.sowens.StockedMac", isDirectory: true)
            .appendingPathComponent("PrivateCatalogueMirror", isDirectory: true)
    }

    static func read(root: URL, after old: UUID?) -> Snapshot? {
        guard directory(root), let stamp = bytes(root.appendingPathComponent("current.json"), max: 4_096),
              let m = try? JSONDecoder().decode(Manifest.self, from: stamp),
              m.schemaVersion == 1, let gen = UUID(uuidString: m.generation), gen != old else { return nil }
        let folder = root.appendingPathComponent(m.generation, isDirectory: true)
        guard directory(folder),
              let recipes = bytes(folder.appendingPathComponent("recipes.json"), max: 128 * 1024 * 1024),
              let harvest = bytes(folder.appendingPathComponent("harvest-recipes.json"), max: 128 * 1024 * 1024),
              digest(recipes) == m.recipesSHA256, digest(harvest) == m.harvestSHA256,
              let library = try? JSONDecoder().decode([UserRecipe].self, from: recipes),
              let drafts = try? JSONCoding.decoder().decode([RecipeDraft].self, from: harvest),
              library.count <= 25_000, drafts.count <= 25_000,
              bytes(root.appendingPathComponent("current.json"), max: 4_096) == stamp else { return nil }
        let candidates = drafts.compactMap { d -> (recipe: UserRecipe, photo: URL)? in
            guard !Task.isCancelled, d.reviewState != .rejected,
                  !d.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let source = [d.source.canonicalURL, d.source.url]
                .compactMap({ $0 }).first(where: { MacLocalCatalogueProjection.sourceIdentity($0) != nil })
                else { return nil }
            var r = UserRecipe(title: d.title)
            r.id = d.id
            r.dateCreated = d.createdAt
            r.updatedAt = d.updatedAt.timeIntervalSince1970 * 1_000
            let times = d.times.normalized()
            r.prepTime = times.prepMinutes.map { "\($0) min" } ?? ""
            r.cookTime = (times.cookMinutes ?? times.totalMinutes).map { "\($0) min" } ?? ""
            r.sourceURL = source
            r.sourceName = d.source.attribution ?? d.source.host
            r.description = d.summary ?? ""
            r.cuisine = d.cuisines.first ?? ""
            r.tags = d.keywords + d.diets
            r.categories = d.categories
            r.ingredients = d.ingredientSections.flatMap(\.items).enumerated().map { index, item in
                let b = Array(SHA256.hash(data: Data("\(d.id.uuidString):\(index)".utf8)))
                let id = UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], (b[6] & 0xf) | 0x80, b[7],
                                     (b[8] & 0x3f) | 0x80, b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
                return RecipeIngredient(id: id, name: item.name ?? item.raw,
                                 amount: [item.quantityText ?? item.quantity.map { String($0) }, item.unit].compactMap { $0 }.joined(separator: " "),
                                 quantity: item.quantity, unit: item.unit, prep: item.preparation)
            }
            r.ingredients = r.ingredients.filter { !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            r.instructions = d.instructionSections.flatMap(\.steps).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard r.ingredients.count >= 2, !r.instructions.isEmpty,
                  let photo = checkedPhotoURL(root: root, name: d.image?.localPath.map { URL(fileURLWithPath: $0).lastPathComponent }) else { return nil }
            if let servings = d.servings, servings.isFinite, (1...10_000).contains(servings) { r.servings = Int(servings.rounded()) }
            r.imageURL = photo.absoluteString
            r.collectionSavedByUser = false
            return (r, photo)
        }
        guard !Task.isCancelled else { return nil }
        let verified = validatedPhotos(candidates.map(\.photo), root: root)
        let imported = candidates.compactMap { verified.contains($0.photo) ? $0.recipe : nil }
        let importedSources = Set(imported.compactMap { MacLocalCatalogueProjection.sourceIdentity($0.sourceURL) })
        let normalized = library.compactMap { value -> UserRecipe? in
            guard let source = MacLocalCatalogueProjection.sourceIdentity(value.sourceURL), !importedSources.contains(source) else { return nil }
            var copy = value
            copy.collectionSavedByUser = false
            copy.portableSource = nil
            copy.imageData = nil
            copy.imageURL = copy.imageURL.flatMap { CooklangFederationPolicy.publicURL($0)?.absoluteString }
            return copy
        }
        guard !Task.isCancelled, bytes(root.appendingPathComponent("current.json"), max: 4_096) == stamp else { return nil }
        let snapshot = Snapshot(generation: gen, recipes: imported + normalized)
        guard !Task.isCancelled, bytes(root.appendingPathComponent("current.json"), max: 4_096) == stamp else { return nil }
        return snapshot
    }

    /// Keep the existing byte/thumbnail checks, once per distinct file, with at
    /// most four concurrent decodes and no retained photo bytes.
    private static func validatedPhotos(_ urls: [URL], root: URL) -> Set<URL> {
        let paths = Array(Set(urls))
        let workers = min(paths.count, 4)
        guard workers > 0 else { return [] }
        let result = VerifiedPhotoSet()
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            var local: Set<URL> = []
            for index in stride(from: worker, to: paths.count, by: workers) {
                let url = paths[index]
                if autoreleasepool(invoking: { photoBytes(url, root: root) != nil }) {
                    local.insert(url)
                }
            }
            result.add(local)
        }
        return result.snapshot
    }

    private final class VerifiedPhotoSet: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: Set<URL> = []
        func add(_ found: Set<URL>) { lock.withLock { urls.formUnion(found) } }
        var snapshot: Set<URL> { lock.withLock { urls } }
    }

    static func checkedPhotoURL(root: URL, name: String?) -> URL? {
        guard let name, name.utf8.count <= 180,
              name.range(of: #"^[A-Za-z0-9_-][A-Za-z0-9_.-]*\.(jpg|jpeg|png|webp|heic)$"#, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        let folder = root.appendingPathComponent("Images", isDirectory: true)
        guard directory(root), directory(folder) else { return nil }
        let url = folder.appendingPathComponent(name)
        return safeFile(url, max: 20 * 1024 * 1024) ? url : nil
    }

    static func photoBytes(_ candidate: URL, root: URL) -> Data? {
        guard candidate.isFileURL, let checked = checkedPhotoURL(root: root, name: candidate.lastPathComponent),
              checked.path == candidate.path, let data = bytes(checked, max: 20 * 1024 * 1024),
              MacRecipeImagePolicy.isVerifiedCatalogueImage(data) else { return nil }
        return data
    }

    private static func directory(_ path: URL) -> Bool {
        guard let values = try? path.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink == false && ownerOnly(path)
    }
    private static func ownerOnly(_ path: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path.path),
              let mode = attrs[.posixPermissions] as? NSNumber,
              let uid = attrs[.ownerAccountID] as? NSNumber else { return false }
        return mode.intValue & 0o077 == 0 && uid.uint32Value == geteuid()
    }
    private static func safeFile(_ path: URL, max: Int) -> Bool {
        guard let values = try? path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              let size = values.fileSize, (1...max).contains(size) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink == false && ownerOnly(path)
    }
    private static func bytes(_ path: URL, max: Int) -> Data? {
        guard safeFile(path, max: max), let file = try? FileHandle(forReadingFrom: path) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: max + 1), (1...max).contains(data.count) else { return nil }
        return data
    }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

nonisolated struct MacApprovedCataloguePage: Sendable {
    let revision: String?
    let nextCursor: String?
    let entries: [MacApprovedCatalogueRecipe]
    let withdrawn: [String]

    static let maxPageBytes = 2 * 1024 * 1024
    static let photoPrefix = "https://api.sowensstudios.com/stocked/harvest/approved-photo/"

    static func validID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func ownsPhoto(_ url: String, id: String) -> Bool {
        let start = photoPrefix + id + "/"
        guard url.hasPrefix(start), url.hasSuffix(".jpg") else { return false }
        return validID(String(url.dropFirst(start.count).dropLast(4)))
    }

    static func decode(_ data: Data, after cursor: String?) throws -> Self {
        let malformed = URLError(.cannotDecodeContentData)
        guard data.count <= maxPageBytes,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["version"] as? Int == 2, object["schemaVersion"] as? Int == 2,
              object["catalogueKind"] as? String == "managed-v1",
              let rows = object["recipes"] as? [[String: Any]],
              let withdrawals = object["withdrawnRecipeIDs"] as? [String],
              withdrawals.count <= 100, rows.count <= 100 - withdrawals.count,
              object["count"] as? Int == rows.count, let complete = object["complete"] as? Bool else { throw malformed }
        let revision = object["catalogueRevision"] as? String
        let virgin = object["catalogueRevision"] is NSNull && complete && cursor == nil &&
            rows.isEmpty && withdrawals.isEmpty
        guard revision.map({ UUID(uuidString: $0) != nil }) ?? virgin else { throw malformed }
        let recipeIDs = rows.compactMap { $0["id"] as? String }
        let ids = recipeIDs + withdrawals
        guard recipeIDs.count == rows.count, Set(ids).count == ids.count,
              ids.allSatisfy({ validID($0) && $0 > (cursor ?? "") }) else { throw malformed }
        let next = object["nextCursor"] as? String
        guard complete ? object["nextCursor"] is NSNull : (next != nil && next == ids.max()) else { throw malformed }
        let decoded = try MacPublicRecipePage.decode(data, baseURL: "https://api.sowensstudios.com")
        // The legacy decoder is used only as a text/ingredient mapper. Canonical
        // identity, provenance, row count and image ownership are enforced here.
        guard decoded.recipes.count == rows.count else { throw malformed }
        let entries = try zip(zip(rows, recipeIDs), decoded.recipes).map { pair, decodedRecipe in
            let (row, id) = pair
            var recipe = decodedRecipe
            recipe.collectionSavedByUser = false
            guard let image = recipe.imageURL, ownsPhoto(image, id: id) else { throw malformed }
            let duration = (row["totalTime"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return MacApprovedCatalogueRecipe(catalogueID: id, recipe: recipe,
                                              totalTime: duration.flatMap { $0.isEmpty ? nil : $0 })
        }
        return Self(revision: revision, nextCursor: next, entries: entries, withdrawn: withdrawals)
    }
}

nonisolated private struct MacApprovedCatalogueCache: Codable, Sendable {
    struct Snapshot: Codable, Sendable {
        let revision: String?
        var rows: [String: MacApprovedCatalogueRecipe]
        let finishedAt: Date
    }

    struct Walk: Codable, Sendable {
        let revision: String?
        var rows: [String: MacApprovedCatalogueRecipe] = [:]
        var cursor: String?
        var pages = 0
    }

    static let maxRows = 20_000
    static let maxPages = 400
    static let maxBytes = 128 * 1024 * 1024
    var committed: Snapshot?
    var pending: Walk?

    mutating func withdraw(_ ids: [String]) -> Bool {
        var changed = false
        for id in ids {
            if committed?.rows.removeValue(forKey: id) != nil { changed = true }
            if pending?.rows.removeValue(forKey: id) != nil { changed = true }
        }
        return changed
    }

    mutating func accept(_ page: MacApprovedCataloguePage) throws {
        guard var walk = pending, walk.revision == page.revision, walk.pages < Self.maxPages,
              walk.rows.count + page.entries.count <= Self.maxRows else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        for entry in page.entries { walk.rows[entry.catalogueID] = entry }
        walk.pages += 1
        if let next = page.nextCursor {
            walk.cursor = next
            pending = walk
        } else {
            committed = Snapshot(revision: walk.revision, rows: walk.rows, finishedAt: Date())
            pending = nil
        }
    }

    static func read(from url: URL) -> Self? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= maxBytes, let bytes = try? Data(contentsOf: url),
              bytes.count <= maxBytes, let cache = try? JSONDecoder().decode(Self.self, from: bytes) else { return nil }
        func valid(_ rows: [String: MacApprovedCatalogueRecipe]) -> Bool {
            rows.count <= maxRows && rows.allSatisfy { id, row in
                id == row.catalogueID && MacApprovedCataloguePage.validID(id) &&
                MacApprovedCataloguePage.ownsPhoto(row.recipe.imageURL ?? "", id: id)
            }
        }
        guard cache.committed.map({ valid($0.rows) }) ?? true,
              cache.pending.map({ $0.pages > 0 && $0.pages < maxPages && valid($0.rows) &&
                  $0.cursor.map(MacApprovedCataloguePage.validID) == true }) ?? true else { return nil }
        return cache
    }

    func write(to url: URL) throws {
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.maxBytes else { throw URLError(.dataLengthExceedsMaximum) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

nonisolated enum MacApprovedCatalogueTransport {
    static var defaultCacheURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.sowens.StockedMac", isDirectory: true)
            .appendingPathComponent("approved-catalogue-v2.json")
    }

    static func request(after cursor: String?) throws -> URLRequest {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "api.sowensstudios.com"
        parts.path = "/stocked/harvest/approved-recipes"
        parts.queryItems = [URLQueryItem(name: "pageSize", value: "100")]
        if let cursor {
            guard MacApprovedCataloguePage.validID(cursor) else { throw URLError(.badURL) }
            parts.queryItems?.append(URLQueryItem(name: "cursor", value: cursor))
        }
        guard let url = parts.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        return request
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    static func read(_ request: URLRequest) async throws -> Data {
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == request.url, http.mimeType == "application/json",
              response.expectedContentLength <= Int64(MacApprovedCataloguePage.maxPageBytes) else {
            stream.task.cancel()
            throw URLError(.badServerResponse)
        }
        var result = Data()
        for try await byte in stream {
            guard result.count < MacApprovedCataloguePage.maxPageBytes else {
                stream.task.cancel()
                throw URLError(.dataLengthExceedsMaximum)
            }
            result.append(byte)
        }
        return result
    }

    nonisolated private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
nonisolated struct MacPublicRecipePage: Sendable {
    var recipes: [UserRecipe]
    var complete: Bool?
    var nextCursor: String?
    var rejectedCount: Int = 0

    static func identity(_ recipe: UserRecipe) -> String {
        guard let raw = recipe.sourceURL, var url = URLComponents(string: raw) else { return recipe.id.uuidString }
        url.fragment = nil
        url.queryItems = url.queryItems?.filter {
            !$0.name.lowercased().hasPrefix("utm_") && !["fbclid", "gclid", "ref"].contains($0.name.lowercased())
        }
        if url.queryItems?.isEmpty == true { url.queryItems = nil }
        url.scheme = url.scheme?.lowercased()
        url.host = url.host?.lowercased()
        if url.port == 443 { url.port = nil }
        if url.path.count > 1 && url.path.hasSuffix("/") { url.path.removeLast() }
        return url.string ?? raw
    }

    private static func stableUUID(for rawID: String) -> UUID {
        func hash(_ input: String) -> UInt64 {
            input.utf8.reduce(UInt64(0xcbf29ce484222325)) { partial, byte in
                (partial ^ UInt64(byte)) &* 0x100000001b3
            }
        }
        let first = hash(rawID)
        let second = hash("harvest-salt::" + rawID)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        for value in [first, second] {
            for index in 0..<8 {
                let shift = UInt64(8 * (7 - index))
                bytes.append(UInt8((value >> shift) & 0xff))
            }
        }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    static func decode(_ data: Data, baseURL: String) throws -> Self {
        guard data.count <= 16 * 1024 * 1024 else {
            throw MacServiceError.malformedResponse("Catalogue page is too large")
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["recipes"] as? [[String: Any]] else {
            throw MacServiceError.malformedResponse("Missing catalogue recipes")
        }
        // Legacy unpaged responses remain compatible with the retained server index.
        guard rows.count <= (object["complete"] == nil ? 8000 : 100) else {
            throw MacServiceError.malformedResponse("Catalogue page exceeds the record limit")
        }
        let formatter = ISO8601DateFormatter()
        func date(_ value: Any?) -> Date? {
            guard let text = value as? String else { return nil }
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let parsed = formatter.date(from: text) { return parsed }
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: text)
        }
        var recipes: [UserRecipe] = []
        recipes.reserveCapacity(rows.count)
        for row in rows {
            guard let rawID = row["id"] as? String, !rawID.isEmpty,
                  let rawTitle = row["title"] as? String,
                  let source = row["sourceURL"] as? String,
                  let sourceURL = URL(string: source), sourceURL.scheme?.lowercased() == "https", sourceURL.host != nil,
                  sourceURL.user == nil, sourceURL.password == nil,
                  let rawSteps = row["instructions"] as? [String] else { continue }
            let title = RecipeTitlePolicy.cleaned(rawTitle)
            let steps = rawSteps.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !title.isEmpty, title.count <= 500, !steps.isEmpty else { continue }
            let rawImage = (row["imageURL"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? row["image"] as? String ?? ""
            guard !rawImage.isEmpty,
                  let image = URL(string: rawImage, relativeTo: URL(string: baseURL))?.absoluteURL,
                  image.scheme?.lowercased() == "https", image.host != nil,
                  image.user == nil, image.password == nil,
                  MacRecipeImagePolicy.isLikelyRecipeImageURL(image.absoluteString, sourceURL: source) else { continue }
            var recipe = UserRecipe(title: title)
            if let uuid = UUID(uuidString: rawID) { recipe.id = uuid }
            else {
                // Match iOS HarvestWireRecipe's stable UUID for historical non-UUID ids.
                recipe.id = stableUUID(for: rawID)
            }
            recipe.description = row["description"] as? String ?? ""
            recipe.instructions = steps
            recipe.ingredients = (row["ingredients"] as? [[String: Any]] ?? []).compactMap {
                guard let raw = $0["name"] as? String else { return nil }
                let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return nil }
                return RecipeIngredient(name: name, amount: ($0["amount"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
            }
            guard !recipe.ingredients.isEmpty else { continue }
            recipe.imageURL = image.absoluteString
            recipe.sourceURL = source
            recipe.sourceName = row["attribution"] as? String ?? sourceURL.host
            recipe.author = row["author"] as? String
            recipe.license = row["license"] as? String
            recipe.imageAttribution = row["imageAttribution"] as? String
            recipe.notes = [("Author", recipe.author), ("Recipe license", recipe.license), ("Photo credit", recipe.imageAttribution)]
                .compactMap { key, value in value?.nilIfBlank.map { "\(key): \($0)" } }.joined(separator: "\n")
            var seenTags = Set<String>()
            recipe.tags = (row["tags"] as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seenTags.insert($0.lowercased()).inserted }
            recipe.categories = row["categories"] as? [String]
            recipe.cuisine = row["cuisine"] as? String ?? ""
            recipe.servings = min(1000, max(1, row["servings"] as? Int ?? 4))
            recipe.prepTime = row["prepTime"] as? String ?? ""
            recipe.cookTime = row["cookTime"] as? String ?? ""
            recipe.dateCreated = date(row["importedAt"]) ?? date(row["storedAt"]) ?? .distantPast
            recipe.updatedAt = row["updatedAt"] as? Double ?? (date(row["storedAt"]) ?? recipe.dateCreated).timeIntervalSince1970 * 1000
            recipe.lastWriterID = "shared-catalogue"
            recipes.append(recipe)
        }
        return Self(recipes: recipes, complete: object["complete"] as? Bool, nextCursor: object["nextCursor"] as? String,
                    rejectedCount: rows.count - recipes.count)
    }
}
