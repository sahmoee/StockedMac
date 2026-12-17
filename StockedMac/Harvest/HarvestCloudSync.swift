// HarvestCloudSync.swift — pushes approved harvest recipes to the Stocked Worker cache.
//
// The old plan was "store recipes and images on the cPanel host". The Worker abandoned
// that origin (see worker/src/apps/stocked/src/content.js — cPanel is retired; content is
// served from KV / the site repo, edge-cached). So the Mac pushes to the Worker instead:
//
//   POST /harvest/cache   { schemaVersion: 1, recipes: [ … ] }     (chunks of 20)
//   POST /harvest/image   { id, imageBase64, mediaType }           (one per image)
//   POST /harvest/delete  { schemaVersion: 1, ids: [ … ] }         (chunks of 20)
//
// and every device reads back:
//
//   GET  /harvest/recipes            — the cached recipe JSON, edge-cached
//   GET  /harvest/img/<id>.jpg       — the cached image, 30-day edge cache
//
// Same endpoint, same `X-Stocked-Key` header as every other Worker call, so the iOS app
// needs no new credentials — only the two GET routes, which it can adopt whenever it is
// ready. Only recipes whose image bytes are on disk are pushed; the Worker cache carries
// the same guarantee the kitchen does: nothing without a picture.

import Foundation
import CryptoKit
import ImageIO
import Security
import LocalAuthentication

/// A narrowly scoped local opt-out marker for private replica rows. Never read or
/// transmit recipe bodies here. The catch-up marker is a fallback for pre-manifest images.
nonisolated enum HarvestReplicaPublicationPolicy {
    private struct Manifest: Decodable { let schemaVersion: Int; let recipeIDs: [UUID] }

    static func ids(at path: URL) -> Set<UUID> {
        guard let info = try? path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink == false,
              let size = info.fileSize, (1...900_000).contains(size),
              let mode = (try? FileManager.default.attributesOfItem(atPath: path.path))?[.posixPermissions] as? NSNumber,
              (mode.intValue & 0o077) == 0,
              let data = try? Data(contentsOf: path), data.count == size,
              let decoded = try? JSONDecoder().decode(Manifest.self, from: data),
              decoded.schemaVersion == 1, decoded.recipeIDs.count <= 20_000 else { return [] }
        return Set(decoded.recipeIDs)
    }

    static func blocks(_ draft: RecipeDraft, ids: Set<UUID>) -> Bool {
        blocks(id: draft.id, localPhoto: draft.image?.localPath, ids: ids)
    }

    static func blocks(id: UUID, localPhoto: String?, ids: Set<UUID>) -> Bool {
        if ids.contains(id) { return true }
        guard let localPhoto else { return false }
        let url = URL(fileURLWithPath: localPhoto)
        return url.lastPathComponent.hasPrefix("imac-catchup-")
            || url.deletingLastPathComponent().lastPathComponent == "iMacCatalogueCatchup"
    }
}

@MainActor
enum HarvestCloudSync {

    struct PushResult: Sendable {
        var recipes: Int
        var images: Int
    }

    /// Recipes per POST. The Worker caps bodies at 2 MB; twenty text-only recipes stay
    /// comfortably under it, and images travel separately.
    private static let chunkSize = 20
    /// Image budget per upload. Below the household-sync ceiling on purpose: this cache
    /// serves lists, not wallpaper.
    private static let maxImageBytes = 350_000

    /// Separate operator grant. Never fall back to the general Worker key or use
    /// a Keychain item that requires interaction, so app launch cannot prompt.
    static func configuredImporterPublisher() -> HarvestModel.ImporterPublisher? {
        guard MacWorkerClient.isConfigured,
              let base = MacWorkerClient.endpoint, base.scheme == "https",
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              let token = publisherToken() else { return nil }
        return { draft, rightsReference, photo in
            try await pushImporterDraft(draft, rightsReference: rightsReference, originalPhoto: photo, base: base, token: token)
        }
    }

    /// Same operator grant as above. Publishes facts-only linked rows: title, ingredients, times,
    /// servings, categories, the source page and its credit. Never directions or photos.
    static func configuredLinkedPublisher() -> HarvestModel.LinkedPublisher? {
        guard MacWorkerClient.isConfigured,
              let base = MacWorkerClient.endpoint, base.scheme == "https",
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              let token = publisherToken() else { return nil }
        return { body in try await pushLinkedRows(body, base: base, token: token) }
    }

    /// A linked catalogue row for an imported recipe, or nil when the page is not a complete
    /// recipe (title, two or more ingredients, at least one step) on a public https address.
    static func linkedPayload(for draft: RecipeDraft) -> [String: Any]? {
        let candidates = [draft.source.canonicalURL, draft.source.url]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard let source = candidates.first(where: { LinkedSourcePolicy.canonicalKey($0) != nil }),
              let page = LinkedSourcePolicy.pageURL(source),
              let id = LinkedSourcePolicy.canonicalKey(source) else { return nil }
        let full = payload(for: draft)
        let title = (full["title"] as? String) ?? ""
        let ingredients = ((full["ingredients"] as? [[String: Any]]) ?? []).filter {
            !(($0["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let hasSteps = draft.instructionSections.flatMap(\.steps)
            .contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !title.isEmpty, ingredients.count >= 2, hasSteps else { return nil }
        let host = page.url.host?.lowercased() ?? ""
        let fallbackCredit = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let credit = page.publisher.name
            ?? ((full["attribution"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : String($0.prefix(200)) }
            ?? fallbackCredit
        var row: [String: Any] = [
            "contentMode": "linked", "id": id, "title": title, "sourceURL": page.url.absoluteString,
            "attribution": credit, "rightsStatus": "unverified", "ingredients": Array(ingredients.prefix(150)),
            "categories": full["categories"] ?? [], "tags": full["tags"] ?? [], "cuisine": full["cuisine"] ?? "",
        ]
        for key in ["prepTime", "cookTime", "servings"] { if let value = full[key] { row[key] = value } }
        return row
    }

    /// A linked record is not eligible for delivery until this importer has a cached,
    /// meaningful photo from the publisher. Only metadata, never the photo, is sent.
    static func verifiedLinkedPayload(for draft: RecipeDraft) -> [String: Any]? {
        // The standards checklist (title, ingredients and amounts, method, clean text, photo) gates sharing.
        guard draft.standards.requiredPassed, let row = linkedPayload(for: draft),
              verifiesLinkedPhoto(draft) else { return nil }
        return row
    }

    nonisolated static func verifiesLinkedPhoto(_ draft: RecipeDraft) -> Bool {
        guard let image = draft.image,
              MacRecipeImagePolicy.isLikelyRecipeImageURL(image.originalURL, sourceURL: draft.source.url),
              let path = image.localPath else { return false }
        let file = URL(fileURLWithPath: path)
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (4_097...12_000_000).contains(size), let data = try? Data(contentsOf: file),
              MacRecipeImagePolicy.isVerifiedCatalogueImage(data) else { return false }
        return true
    }

    struct MobileLink: Decodable, Equatable, Identifiable, Sendable {
        let submissionId: UUID
        let sourceURL: URL
        var id: UUID { submissionId }
    }
    private struct MobileEnvelope: Decodable {
        struct Entry: Decodable {
            struct Recipe: Decodable {
                let contentMode: String?
                let sourceURL: String?
            }
            let submissionId: UUID
            let recipe: Recipe
        }
        let recipes: [Entry]
        let nextCursor: String?
    }
    private struct MobileReceipt: Decodable {
        let submissionId: UUID
        let status: String
    }

    static func pendingMobileLinks() async throws -> [MobileLink] {
        try await pendingMobileLinks { cursor in
            try await mobileReviewRequest("", method: "GET", cursor: cursor)
        }
    }

    static func pendingMobileLinks(fetchPage: (String?) async throws -> Data) async throws -> [MobileLink] {
        var cursor: String?
        var seenCursors = Set<String>()
        var seenLinks = Set<UUID>()
        var links: [MobileLink] = []
        // An empty filtered page can still have a continuation. Never mistake it
        // for an empty inbox; stop a repeated or excessively long cursor chain.
        for _ in 0..<20 {
            try Task.checkCancellation()
            let data = try await fetchPage(cursor)
            let payload = try JSONDecoder().decode(MobileEnvelope.self, from: data)
            for entry in payload.recipes {
                guard entry.recipe.contentMode == "linked", let link = entry.recipe.sourceURL,
                      let page = LinkedSourcePolicy.pageURL(link),
                      seenLinks.insert(entry.submissionId).inserted else { continue }
                links.append(MobileLink(submissionId: entry.submissionId, sourceURL: page.url))
            }
            guard let next = payload.nextCursor else { return links }
            guard !next.isEmpty, next.utf8.count <= 128, seenCursors.insert(next).inserted else {
                throw MacServiceError.malformedResponse("The mobile review inbox stopped paging.")
            }
            cursor = next
        }
        throw MacServiceError.malformedResponse("The mobile review inbox has more pages than can be shown in one refresh.")
    }

    static func confirmMobileLink(_ pending: MobileLink) async throws {
        let data = try await mobileReviewRequest("/" + pending.id.uuidString.lowercased() + "/confirm-linked", method: "POST")
        let receipt = try JSONDecoder().decode(MobileReceipt.self, from: data)
        guard receipt.submissionId == pending.id, receipt.status == "published" else {
            throw MacServiceError.malformedResponse("The catalogue did not confirm the mobile import.")
        }
    }

    private static func mobileReviewRequest(_ suffix: String, method: String, cursor: String? = nil) async throws -> Data {
        guard MacWorkerClient.isConfigured, let base = MacWorkerClient.endpoint,
              base.scheme == "https", base.user == nil, base.password == nil,
              base.query == nil, base.fragment == nil, let token = publisherToken() else {
            throw MacServiceError.invalidRequest("The Stocked catalogue publisher is not configured on this Mac.")
        }
        guard var components = URLComponents(url: base.appendingPathComponent("recipes/contributions/review" + suffix),
                                             resolvingAgainstBaseURL: false) else {
            throw MacServiceError.invalidRequest("Invalid mobile review endpoint.")
        }
        if let cursor { components.queryItems = [URLQueryItem(name: "cursor", value: cursor)] }
        guard let url = components.url else {
            throw MacServiceError.invalidRequest("Invalid mobile review endpoint.")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        MacBuildConfig.authorizeWorkerRequest(&request)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: CatalogueNoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MacServiceError.malformedResponse("The catalogue did not respond.")
        }
        guard http.statusCode == 200 else { throw MacServiceError.httpStatus(http.statusCode, nil) }
        guard http.mimeType == "application/json", http.expectedContentLength <= 128 * 1024 else {
            throw MacServiceError.malformedResponse("Unexpected catalogue response.")
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 128 * 1024 else {
                throw MacServiceError.malformedResponse("Catalogue response is too large.")
            }
            data.append(byte)
        }
        return data
    }

    private static func pushLinkedRows(_ body: Data, base: URL, token: String) async throws -> Int {
        var request = URLRequest(url: base.appendingPathComponent("harvest/managed-linked-cache"))
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        MacBuildConfig.authorizeWorkerRequest(&request)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request, delegate: CatalogueNoRedirects())
        guard let http = response as? HTTPURLResponse else {
            throw MacServiceError.malformedResponse("The catalogue did not respond.")
        }
        guard (200..<300).contains(http.statusCode) else { throw MacServiceError.httpStatus(http.statusCode, nil) }
        guard let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              receipt["ok"] as? Bool == true, receipt["schemaVersion"] as? Int == 2,
              let stored = receipt["stored"] as? Int, receipt["preserved"] is Int else {
            throw MacServiceError.malformedResponse("The catalogue did not confirm the recipes.")
        }
        return stored
    }

    private static func publisherToken() -> String? {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.sowens.stockedmac.recipe-catalogue",
            kSecAttrAccount as String: "operator-publisher",
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
            kSecUseAuthenticationContext as String: context,
            kSecAttrSynchronizable as String: false
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let token = String(data: data, encoding: .utf8),
              (32...128).contains(token.utf8.count),
              token.utf8.allSatisfy({
                  (65...90).contains($0) || (97...122).contains($0) ||
                      (48...57).contains($0) || $0 == 45 || $0 == 95
              }) else { return nil }
        return token
    }

    static func reviewedInboxDraft(_ row: MacInterchangeRecipe) throws -> RecipeDraft {
        guard row.contentProblems.isEmpty, row.publicationProblems.isEmpty,
              let url = CooklangFederationPolicy.publicURL(row.sourceURL), let host = url.host,
              url.query == nil, url.fragment == nil else {
            throw MacServiceError.invalidRequest("A complete recipe and its public source are required.")
        }
        let items = row.ingredients.compactMap { $0.nilIfBlank }.map {
            IngredientParser().parseItem(IngredientItem(raw: $0))
        }
        return RecipeDraft(id: row.id, title: row.title, summary: row.summary.nilIfBlank,
            source: HarvestSource(url: url.absoluteString, canonicalURL: nil, host: host,
                                  author: row.author.nilIfBlank, attribution: row.sourceName.nilIfBlank ?? host),
            image: RecipeImage(originalURL: row.imageURL, localPath: nil),
            ingredientSections: [.init(name: nil, items: items)],
            instructionSections: [.init(name: nil, steps: row.instructions.compactMap { $0.nilIfBlank })],
            yield: row.yield.nilIfBlank,
            servings: MacRecipeInterchangeAdapter.servingCount(from: row.yield).map(Double.init),
            cuisines: row.cuisines, categories: row.categories, keywords: row.tags,
            parser: "reviewed-inbox", sourceFingerprint: url.absoluteString)
    }

    /// Shared Catalogue publishing never asks for a license, a rights note or a
    /// permission checkbox — Key removed that gate on 2026-12-16 and it must not come back.
    /// Recipes keep their source credit. A blank reference falls back to this default.
    /// Guarded by PresentationTests/PublishingNoLicenseGateTests.swift.
    static let defaultCatalogueRightsReference = "Source credited in Stocked"

    static func catalogueRightsReference(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.isEmpty ? defaultCatalogueRightsReference : trimmed
        guard value.utf8.count <= 512,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return value
    }

    static func publishReviewedInbox(_ row: MacInterchangeRecipe, rightsReference: String, photo: Data) async throws {
        guard MacWorkerClient.isConfigured, let base = MacWorkerClient.endpoint,
              base.scheme == "https", base.user == nil, base.password == nil,
              base.query == nil, base.fragment == nil, let token = publisherToken() else {
            throw MacServiceError.notConfigured("Shared Catalogue publishing on this Mac")
        }
        let draft = try reviewedInboxDraft(row)
        try await pushImporterDraft(draft, rightsReference: rightsReference, originalPhoto: photo,
                                    base: base, token: token, photoCredit: row.imageCredit.nilIfBlank)
    }

    static func reviewedCatalogueBody(_ draft: RecipeDraft, rightsReference: String,
                                      originalPhoto: Data, photoCredit: String? = nil) throws -> (body: Data, digest: String) {
        guard let rights = catalogueRightsReference(rightsReference), draft.reviewState != .rejected,
              draft.exportProblems.isEmpty,
              draft.ingredientSections.flatMap(\.items).contains(where: { $0.raw.nilIfBlank != nil }),
              draft.instructionSections.flatMap(\.steps).contains(where: { $0.nilIfBlank != nil }),
              MacRecipeImagePolicy.isVerifiedCatalogueImage(originalPhoto) else {
            throw MacServiceError.invalidRequest("A complete recipe and a verified photo are required.")
        }
        var recipe = payload(for: draft)
        // Only the reviewed recipe and a clean copy of its reviewed photo can leave the Mac.
        recipe.removeValue(forKey: "image")
        if let photoCredit { recipe["imageAttribution"] = String(photoCredit.prefix(512)) }
        guard let original = recipe["sourceURL"] as? String,
              let originalURL = CooklangFederationPolicy.publicURL(original),
              originalURL.query == nil, originalURL.fragment == nil,
              let image = recipe["imageURL"] as? String,
              let url = CooklangFederationPolicy.publicURL(image),
              MacRecipeImagePolicy.isLikelyRecipeImageURL(image, sourceURL: recipe["sourceURL"] as? String),
              url.query == nil, url.fragment == nil else {
            throw MacServiceError.invalidRequest("A public recipe photo is required.")
        }
        recipe["portableSource"] = ["catalogueSharingApproved": true]
        guard let encoded = downsampledJPEG(originalPhoto, toAtMost: maxImageBytes),
              let photo = withoutJPEGMetadata(encoded),
              MacRecipeImagePolicy.isVerifiedCatalogueImage(photo) else {
            throw MacServiceError.invalidRequest("The approved photo could not be prepared for sharing.")
        }
        let digest = SHA256.hash(data: photo).map { String(format: "%02x", $0) }.joined()
        let body: [String: Any] = ["schemaVersion": 2, "recipe": recipe, "rehostingApproved": true,
                                   "rightsReference": rights, "photoJPEG": photo.base64EncodedString()]
        return (try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]), digest)
    }

    private static func pushImporterDraft(_ draft: RecipeDraft, rightsReference: String, originalPhoto: Data,
                                          base: URL, token: String, photoCredit: String? = nil) async throws {
        let prepared = try reviewedCatalogueBody(draft, rightsReference: rightsReference,
                                                 originalPhoto: originalPhoto, photoCredit: photoCredit)
        var request = URLRequest(url: base.appendingPathComponent("harvest/managed-approved-cache"))
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        MacBuildConfig.authorizeWorkerRequest(&request)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.httpBody = prepared.body
        let (data, response) = try await URLSession.shared.data(for: request, delegate: CatalogueNoRedirects())
        guard let http = response as? HTTPURLResponse else {
            throw MacServiceError.malformedResponse("The catalogue did not respond.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw MacServiceError.httpStatus(http.statusCode, nil)
        }
        guard let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              receipt["ok"] as? Bool == true,
              receipt["schemaVersion"] as? Int == 2, receipt["stored"] as? Int == 1,
              receipt["photoDigest"] as? String == prepared.digest else {
            throw MacServiceError.malformedResponse("The catalogue did not confirm the recipe.")
        }
    }

    private final class CatalogueNoRedirects: NSObject, URLSessionTaskDelegate {
        nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                    willPerformHTTPRedirection response: HTTPURLResponse,
                                    newRequest request: URLRequest,
                                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func push(_ drafts: [RecipeDraft]) async throws -> PushResult {
        guard let base = URL(string: MacBuildConfig.receiptWorkerURL) else {
            throw MacServiceError.notConfigured("The Stocked Worker URL")
        }
        let drafts = drafts.filter { $0.image?.hasLocalFile == true }
        var pushedRecipes = 0
        var pushedImages = 0

        // Recipes, in chunks.
        var index = 0
        while index < drafts.count {
            let chunk = Array(drafts[index..<min(index + chunkSize, drafts.count)])
            index += chunkSize
            let body: [String: Any] = [
                "schemaVersion": 1,
                "clientVersion": "mac-\(MacBuildConfig.version)",
                "recipes": chunk.map(payload(for:)),
            ]
            try await post(body, to: base.appendingPathComponent("harvest/cache"))
            pushedRecipes += chunk.count
        }

        // Images, one at a time, smallest risk of tripping the body cap.
        for draft in drafts {
            guard let path = draft.image?.localPath,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  !data.isEmpty else { continue }
            let jpeg = data.count <= maxImageBytes
                ? data
                : downsampledJPEG(data, toAtMost: maxImageBytes)
            guard let jpeg else { continue }
            let body: [String: Any] = [
                "schemaVersion": 1,
                "id": draft.id.uuidString,
                "mediaType": "image/jpeg",
                "imageBase64": jpeg.base64EncodedString(),
            ]
            do {
                try await post(body, to: base.appendingPathComponent("harvest/image"))
                pushedImages += 1
            } catch {
                // One stubborn image must not sink the whole run; the recipe keeps its
                // original imageURL and the Worker's image proxy can fill in later.
                continue
            }
        }

        return PushResult(recipes: pushedRecipes, images: pushedImages)
    }

    /// Backfills the Mac kitchen's complete recipe collection. This is intentionally
    /// separate from `RecipeDraft`: the Recipes sidebar is backed by `UserRecipe`, and
    /// using only the Harvester review library left existing kitchen recipes unpublished.
    static func pushKitchenRecipes(_ recipes: [UserRecipe]) async throws -> PushResult {
        guard let base = URL(string: MacBuildConfig.receiptWorkerURL) else {
            throw MacServiceError.notConfigured("The Stocked Worker URL")
        }
        // The public catalogue contains imports with original publisher provenance.
        // Manually-created/source-less recipes remain local or household-only.
        let recipes = recipes.filter(MacRecipeImagePolicy.isPublicImport)
        var pushedRecipes = 0
        var pushedImages = 0

        var index = 0
        while index < recipes.count {
            let chunk = Array(recipes[index..<min(index + chunkSize, recipes.count)])
            index += chunkSize
            let body: [String: Any] = [
                "schemaVersion": 1,
                "clientVersion": "mac-\(MacBuildConfig.version)",
                "recipes": chunk.map(kitchenPayload(for:)),
            ]
            try await post(body, to: base.appendingPathComponent("harvest/cache"))
            pushedRecipes += chunk.count
        }

        for recipe in recipes {
            // Imported recipes retain their original full-quality URL. Re-encoding and
            // uploading hundreds of those images on launch was both redundant and the
            // largest source of StockedMac's memory spike. Only personal/local-only
            // images need a Worker-hosted copy.
            guard recipe.imageURL?.nilIfBlank == nil,
                  let data = recipe.imageData, !data.isEmpty else { continue }
            let jpeg = autoreleasepool {
                data.count <= maxImageBytes ? data : downsampledJPEG(data, toAtMost: maxImageBytes)
            }
            guard let jpeg else { continue }
            do {
                try await post([
                    "schemaVersion": 1,
                    "id": recipe.id.uuidString,
                    "mediaType": "image/jpeg",
                    "imageBase64": jpeg.base64EncodedString(),
                ], to: base.appendingPathComponent("harvest/image"))
                pushedImages += 1
            } catch {
                continue
            }
        }
        return PushResult(recipes: pushedRecipes, images: pushedImages)
    }

    static func delete(recipeIDs: Set<UUID>) async throws {
        guard let base = URL(string: MacBuildConfig.receiptWorkerURL) else {
            throw MacServiceError.notConfigured("The Stocked Worker URL")
        }
        let ids = recipeIDs.map(\.uuidString).sorted()
        var index = 0
        while index < ids.count {
            let chunk = Array(ids[index..<min(index + chunkSize, ids.count)])
            index += chunkSize
            try await post([
                "schemaVersion": 1,
                "ids": chunk,
            ], to: base.appendingPathComponent("harvest/delete"))
        }
    }

    // MARK: - Transport

    private static func post(_ body: [String: Any], to url: URL) async throws {
        guard JSONSerialization.isValidJSONObject(body) else {
            throw MacServiceError.invalidRequest("The upload contains unsupported values.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        MacBuildConfig.authorizeWorkerRequest(&request)
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        request.timeoutInterval = 30

        // One short, server-directed retry for a rate-limit or brief outage. Anything longer than
        // ten seconds is the server's stated minimum, so it surfaces to the caller instead.
        for attempt in 0..<2 {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw MacServiceError.malformedResponse("The Worker returned no HTTP response.")
            }
            if http.statusCode == 429 || http.statusCode == 503 {
                let retry = MacWorkerClient.retryAfter(http.value(forHTTPHeaderField: "Retry-After"))
                if attempt == 0, let retry, retry <= 10 {
                    try await Task.sleep(for: .seconds(max(retry, 0.5)))
                    continue
                }
                if http.statusCode == 429 { throw MacServiceError.rateLimited(retryAfter: retry) }
            }
            guard (200..<300).contains(http.statusCode) else {
                let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                throw MacServiceError.httpStatus(http.statusCode, object?["error"] as? String)
            }
            return
        }
    }

    // MARK: - Payload

    /// Built from the draft directly (not through MacHarvestBridge) so the cache schema
    /// is explicit here and cannot drift silently when the bridge's kitchen conversion
    /// changes. Field names follow the curated content feed the iOS app already parses.
    private static func payload(for draft: RecipeDraft) -> [String: Any] {
        let times = draft.times.normalized()
        var tags: [String] = []
        var seen = Set<String>()
        for value in draft.categories + draft.diets + draft.keywords {
            let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(clean.lowercased()).inserted else { continue }
            tags.append(clean)
            if tags.count == 12 { break }
        }

        var dict: [String: Any] = [
            "id": draft.id.uuidString,
            "title": draft.title.trimmingCharacters(in: .whitespacesAndNewlines),
            "description": draft.summary ?? "",
            "cuisine": draft.cuisines.first ?? "",
            "tags": tags,
            "categories": (draft.categories + draft.cuisines + draft.diets).cleanedUnique(),
            "ingredients": draft.ingredientSections.flatMap(\.items).map { item -> [String: Any] in
                let quantity = item.quantityText?.nilIfBlank
                    ?? item.quantity.map { $0 == $0.rounded() ? String(Int($0)) : String($0) }
                let unit = item.unit.flatMap { unit in quantity?.localizedCaseInsensitiveContains(unit) == true ? nil : unit }
                let amount = [quantity, unit].compactMap { $0 }.joined(separator: " ")
                var name = item.name?.nilIfBlank ?? item.raw
                if item.name?.nilIfBlank != nil {
                    if let preparation = item.preparation?.nilIfBlank { name += ", " + preparation }
                    if let notes = item.notes?.nilIfBlank { name += " (" + notes + ")" }
                }
                return ["name": name, "amount": amount]
            },
            "instructions": draft.instructionSections.flatMap(\.steps).filter { !$0.isEmpty },
            "sourceURL": draft.source.canonicalURL?.nilIfBlank ?? draft.source.url,
            "importedBy": "recipe-manager",
            "importedAt": ISO8601DateFormatter().string(from: draft.updatedAt),
            "attribution": SourceAttribution.displayName(
                host: draft.source.host,
                sourceName: draft.source.attribution,
                author: draft.source.author
            ),
            "confidence": draft.confidence,
        ]
        if draft.image?.hasLocalFile == true { dict["image"] = "/harvest/img/\(draft.id.uuidString).jpg" }
        if let url = draft.image?.originalURL.nilIfBlank { dict["imageURL"] = url }
        if let servings = draft.servings, servings > 0 { dict["servings"] = max(1, Int(servings.rounded())) }
        if let prep = times.prepMinutes { dict["prepTime"] = minutesLabel(prep) }
        if let cook = times.cookMinutes { dict["cookTime"] = minutesLabel(cook) }
        if let total = times.totalMinutes { dict["totalTime"] = minutesLabel(total) }
        return dict
    }

    private static func kitchenPayload(for recipe: UserRecipe) -> [String: Any] {
        let source = recipe.sourceName?.nilIfBlank
            ?? sourceMetadata(from: recipe.notes).name
            ?? URL(string: recipe.sourceURL ?? "")?.host
            ?? "Personal recipe"
        let sourceURL = recipe.sourceURL?.nilIfBlank ?? sourceMetadata(from: recipe.notes).url
        let categories = (recipe.categories ?? recipe.tags).cleanedUnique()
        var dict: [String: Any] = [
            "id": recipe.id.uuidString,
            "title": recipe.title,
            "description": recipe.description,
            "cuisine": recipe.cuisine,
            "tags": Array((recipe.tags + categories).cleanedUnique().prefix(12)),
            "categories": categories,
            "ingredients": recipe.ingredients.map { ["name": $0.name, "amount": $0.amount] },
            "instructions": recipe.instructions,
            "importedBy": "recipe-manager",
            "importedAt": ISO8601DateFormatter().string(from: recipe.dateCreated),
            "attribution": source,
            "servings": max(1, recipe.servings),
            "prepTime": recipe.prepTime,
            "cookTime": recipe.cookTime,
        ]
        if let sourceURL { dict["sourceURL"] = sourceURL }
        if let author = recipe.author?.nilIfBlank { dict["author"] = String(author.prefix(2_000)) }
        if let license = recipe.license?.nilIfBlank { dict["license"] = String(license.prefix(2_000)) }
        if let credit = recipe.imageAttribution?.nilIfBlank { dict["imageAttribution"] = String(credit.prefix(2_000)) }
        // Structured file credits are public provenance. Never include the complete
        // notes or original portable file: those may contain private household data.
        for line in recipe.notes.components(separatedBy: .newlines) {
            for (prefix, field) in [("Author: ", "author"), ("Recipe license: ", "license"), ("Photo credit: ", "imageAttribution")] {
                if line.hasPrefix(prefix), dict[field] == nil { dict[field] = String(line.dropFirst(prefix.count).prefix(2_000)) }
            }
        }
        if let imageURL = recipe.imageURL?.nilIfBlank {
            dict["imageURL"] = imageURL
        } else if recipe.imageData != nil {
            dict["image"] = "/harvest/img/\(recipe.id.uuidString).jpg"
        }
        return dict
    }

    private static func sourceMetadata(from notes: String) -> (name: String?, url: String?) {
        guard let line = notes.components(separatedBy: .newlines)
            .first(where: { $0.lowercased().hasPrefix("source:") }) else { return (nil, nil) }
        let value = line.dropFirst("Source:".count).trimmingCharacters(in: .whitespaces)
        let parts = value.components(separatedBy: " — ")
        if parts.count > 1 { return (parts[0].nilIfBlank, parts.dropFirst().joined(separator: " — ").nilIfBlank) }
        if value.hasPrefix("http") { return (URL(string: value)?.host, value) }
        return (value.nilIfBlank, nil)
    }

    private static func minutesLabel(_ minutes: Int) -> String {
        guard minutes > 0 else { return "" }
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? "\(hours) hr" : "\(hours) hr \(rest) min"
    }

    // MARK: - Image downsampling

    /// Same approach as MacHarvestBridge.downsampled, tuned to this cache's budget.
    /// ImageIO adds EXIF/IPTC marker blocks even when only pixel data was supplied.
    /// Keep the JPEG coding segments and scan; discard the optional metadata blocks.
    private static func withoutJPEGMetadata(_ source: Data) -> Data? {
        let bytes = Array(source)
        guard bytes.count >= 4, bytes[0] == 0xff, bytes[1] == 0xd8 else { return nil }
        var output = Data(bytes.prefix(2))
        var offset = 2
        while offset + 4 < bytes.count {
            let marker = bytes[offset + 1]
            let length = Int(bytes[offset + 2]) * 256 + Int(bytes[offset + 3])
            let end = offset + 2 + length
            guard bytes[offset] == 0xff, length >= 2, end < bytes.count else { return nil }
            if marker == 0xda {
                output.append(contentsOf: bytes[offset...])
                return output
            }
            if !(0xe1...0xef).contains(marker) && marker != 0xfe {
                output.append(contentsOf: bytes[offset..<end])
            }
            offset = end
        }
        return nil
    }

    nonisolated static func downsampledJPEG(_ data: Data, toAtMost limit: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        for edge in [1000, 800, 600, 450] as [Int] {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: edge,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
                source, 0, options as CFDictionary
            ) else { continue }
            for quality in [0.7, 0.55, 0.4] as [Double] {
                let out = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(
                    out, "public.jpeg" as CFString, 1, nil
                ) else { return nil }
                CGImageDestinationAddImage(
                    destination,
                    cgImage,
                    [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
                )
                guard CGImageDestinationFinalize(destination) else { return nil }
                if out.length > 0, out.length <= limit { return out as Data }
            }
        }
        return nil
    }
}
