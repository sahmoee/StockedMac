import Foundation
import CryptoKit
import Security
import XCTest
@testable import Stocked

/// Stocked for Mac integration of linked source completion. Synthetic fixtures only: the
/// approved route, the linked route and the publisher are all fakes; nothing leaves the test.
@MainActor
final class MacLinkedSourceCatalogueTests: XCTestCase {
    typealias F = LinkedSourceCompletionTests
    private var folder: URL!

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("mac-linked-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    func testLocalCatalogueProjectsReadOnlyCacheWithoutPrivateRowsOrSourceDuplicates() {
        func row(_ key: Int, _ url: String, saved: Bool = false) -> UserRecipe {
            var recipe = UserRecipe(title: "Recipe")
            recipe.id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", key))!
            recipe.sourceURL = url
            recipe.ingredients = [RecipeIngredient(name: "Salt", amount: "1 tsp")]
            recipe.instructions = ["Mix."]
            recipe.collectionSavedByUser = saved
            return recipe
        }
        let remote = row(1, "https://recipes.example.com/rolls")
        let eligible = row(2, "https://recipes.example.com/pie")
        let duplicate = row(3, "https://www.recipes.example.com/pie/?utm_source=link#photo")
        let privateRecipe = row(4, "https://recipes.example.com/private", saved: true)
        let incomplete = UserRecipe(title: "Incomplete")
        let result = MacLocalCatalogueProjection.rows(
            [duplicate, privateRecipe, eligible, remote, incomplete],
            excludingSources: ["https://www.recipes.example.com/rolls/"], excludingIDs: []
        )
        XCTAssertEqual(result.map(\.recipe.id), [eligible.id])
        XCTAssertEqual(result.map(\.catalogueID), ["cached-" + eligible.id.uuidString])
        XCTAssertEqual(result.first?.linkedLocal, true, "local detail cannot enqueue or publish")
        XCTAssertFalse(eligible.belongsToMyCollection)
    }

    func testPrivateReplicaManifestAndCatchupImagesAreNotPublicationCandidates() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = folder.appendingPathComponent("PrivateCatalogueReplicaIDs.json")
        let replica = UUID()
        let independent = UUID()
        let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "recipeIDs": [replica.uuidString]])
        try data.write(to: manifest)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifest.path)
        let excluded = HarvestReplicaPublicationPolicy.ids(at: manifest)
        XCTAssertEqual(excluded, [replica])
        XCTAssertTrue(HarvestReplicaPublicationPolicy.blocks(id: replica, localPhoto: nil, ids: excluded))
        XCTAssertTrue(HarvestReplicaPublicationPolicy.blocks(id: independent, localPhoto: "/Images/imac-catchup-1.jpg", ids: []))
        XCTAssertTrue(HarvestReplicaPublicationPolicy.blocks(id: independent, localPhoto: "/Images/iMacCatalogueCatchup/abc.jpg", ids: []))
        XCTAssertFalse(HarvestReplicaPublicationPolicy.blocks(id: independent, localPhoto: "/Images/ordinary.jpg", ids: excluded))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifest.path)
        XCTAssertTrue(HarvestReplicaPublicationPolicy.ids(at: manifest).isEmpty)
    }

    func testPrivateMirrorRequiresCompleteOwnerOnlyGenerationAndExactDigests() throws {
        let root = folder.appendingPathComponent("PrivateCatalogueMirror", isDirectory: true)
        let generation = UUID()
        let content = root.appendingPathComponent(generation.uuidString, isDirectory: true)
        let photos = root.appendingPathComponent("Images", isDirectory: true)
        for directory in [root, content, photos] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        var r = UserRecipe(title: "Mirror pie")
        r.sourceURL = "https://recipes.example.com/pie"
        r.ingredients = [RecipeIngredient(name: "Flour", amount: "2 cups")]
        r.instructions = ["Bake."]
        let recipes = try JSONEncoder().encode([r])
        func draft(_ slug: String, state: ReviewState, photo: String = "verified.jpg", ingredients: [String] = ["Flour", "Butter"]) -> RecipeDraft {
            var item = RecipeDraft(title: slug,
               source: HarvestSource(url: "https://recipes.example.com/" + slug, canonicalURL: nil, host: "recipes.example.com", author: nil, attribution: "Fixture Publisher"),
               image: RecipeImage(originalURL: "https://recipes.example.com/photo.jpg", localPath: "/different-mac/" + photo),
               ingredientSections: [IngredientSection(name: nil, items: ingredients.map {
                   IngredientItem(raw: $0, quantity: nil, quantityText: nil, unit: nil, name: $0, preparation: nil, notes: nil)
               })],
               instructionSections: [InstructionSection(name: nil, steps: ["Bake the pastry."])], parser: "fixture", sourceFingerprint: slug)
            item.reviewState = state
            return item
        }
        let verified = draft("photo-pastry", state: .needsReview)
        let rejected = draft("rejected", state: .rejected)
        let incomplete = draft("incomplete", state: .needsReview, ingredients: ["Water"])
        let missingPhoto = draft("missing-photo", state: .approved, photo: "missing.jpg")
        let harvest = try JSONCoding.encoder().encode([rejected, verified, incomplete, missingPhoto])
        func write(_ bytes: Data, to url: URL) throws {
            try bytes.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        func digest(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
        let kitchenURL = content.appendingPathComponent("recipes.json")
        let harvestURL = content.appendingPathComponent("harvest-recipes.json")
        let manifest = root.appendingPathComponent("current.json")
        let metadata = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "generation": generation.uuidString,
            "recipesSHA256": digest(recipes), "harvestSHA256": digest(harvest),
        ])
        try write(recipes, to: kitchenURL)
        try write(metadata, to: manifest)
        XCTAssertNil(MacPrivateCatalogueMirror.read(root: root, after: nil), "incomplete snapshots cannot replace last valid rows")
        try write(harvest, to: harvestURL)
        try write(F.jpeg(width: 800, height: 600), to: photos.appendingPathComponent("verified.jpg"))
        let valid = try XCTUnwrap(MacPrivateCatalogueMirror.read(root: root, after: nil))
        XCTAssertEqual(valid.generation, generation)
        XCTAssertEqual(valid.recipes.map(\.id), [verified.id, r.id])
        XCTAssertTrue(valid.recipes.allSatisfy { $0.collectionSavedByUser == false })
        XCTAssertEqual(valid.rows.map(\.catalogueID), [r.id, verified.id].map(\.uuidString).sorted().map { "mirror-" + $0 })
        XCTAssertTrue(valid.rows.allSatisfy { $0.linkedLocal == true })
        XCTAssertNil(MacPrivateCatalogueMirror.read(root: root, after: generation))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: harvestURL.path)
        XCTAssertNil(MacPrivateCatalogueMirror.read(root: root, after: nil))
        try write(Data("[ ]".utf8), to: harvestURL)
        XCTAssertNil(MacPrivateCatalogueMirror.read(root: root, after: nil), "valid JSON with the wrong digest is not a generation")
        let local = photos.appendingPathComponent("sample.jpg")
        try FileManager.default.createSymbolicLink(at: local, withDestinationURL: kitchenURL)
        XCTAssertNil(MacPrivateCatalogueMirror.checkedPhotoURL(root: root, name: "sample.jpg"))
        XCTAssertNil(MacPrivateCatalogueMirror.checkedPhotoURL(root: root, name: "../sample.jpg"))
    }

    func testReadOnlyProvisionedMirrorProbe() throws {
        guard let path = ProcessInfo.processInfo.environment["STOCKED_MIRROR_PROBE_ROOT"], !path.isEmpty else {
            throw XCTSkip("Only run against an explicitly provided owner-authorized local snapshot.")
        }
        let start = Date()
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let mirror = try XCTUnwrap(MacPrivateCatalogueMirror.read(root: root, after: nil))
        let rows = mirror.rows
        XCTAssertFalse(rows.isEmpty)
        print("MIRROR_PROBE generation=\(mirror.generation.uuidString.lowercased()) decoded=\(mirror.recipes.count) unique=\(rows.count) seconds=\(Date().timeIntervalSince(start))")
    }

    func testBackgroundHouseholdCredentialPolicyNeverPromptsOrCreates() {
        for action in ["pull", "presence", "push", "leave", "invite", "setname", "setrole", "regenerate"] {
            let mode = MacHouseholdCredential.Mode(forPOSTPath: "/household/" + action)
            XCTAssertEqual(mode, .noninteractiveExisting)
            XCTAssertTrue(MacHouseholdCredential.authenticationContext(for: mode).interactionNotAllowed)
            XCTAssertFalse(mode.mayCreate(after: errSecItemNotFound))
            XCTAssertFalse(mode.mayCreate(after: errSecAuthFailed))
            XCTAssertFalse(mode.mayCreate(after: errSecInteractionNotAllowed))
        }
        for action in ["create", "join"] {
            let mode = MacHouseholdCredential.Mode(forPOSTPath: "/household/" + action)
            XCTAssertEqual(mode, .explicitEnrollment)
            XCTAssertFalse(MacHouseholdCredential.authenticationContext(for: mode).interactionNotAllowed)
            XCTAssertTrue(mode.mayCreate(after: errSecItemNotFound))
            XCTAssertFalse(mode.mayCreate(after: errSecInteractionNotAllowed))
            XCTAssertFalse(mode.mayCreate(after: errSecAuthFailed))
            XCTAssertFalse(mode.mayCreate(after: errSecDecode))
        }
    }

    private static func approvedPage(withdrawn: [String] = []) -> Data {
        let w = withdrawn.map { "\"\($0)\"" }.joined(separator: ",")
        return Data("""
        {"version":2,"schemaVersion":2,"catalogueKind":"managed-v1","recipes":[],"withdrawnRecipeIDs":[\(w)],
         "count":0,"complete":true,"catalogueRevision":"\(UUID().uuidString.lowercased())","updatedAt":"2026-12-09T20:40:05.503Z","nextCursor":null}
        """.utf8)
    }

    final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

    func testCompletedLinkedRecipesJoinSharedCatalogueAndHonourWithdrawal() async throws {
        let rows = (1...3).map { n -> String in
            let url = "https://www.foodnetwork.com/recipes/rolls-\(n)"
            return F.row(id: LinkedSourcePolicy.canonicalKey(url)!, source: url)
        }
        let fake = F.FakePublisher()
        fake.set("https://api.sowensstudios.com/stocked/harvest/linked-recipes?pageSize=100&protocol=edition-v1",
                 .init(mime: "application/json", data: F.pageJSON(rows: rows)))
        for n in 1...3 {
            let image = "https://food.fnr.sndimg.com/rolls-\(n).jpg"
            fake.set("https://www.foodnetwork.com/recipes/rolls-\(n)", .init(data: Data(F.publisherHTML(image: image).utf8)))
            fake.set(image, .init(mime: "image/jpeg", data: F.jpeg(width: 800, height: 600)))
        }
        let linked = MacLinkedSourceCatalogue(store: LinkedSourceStore(directory: folder.appendingPathComponent("linked")),
                                              fetch: fake.fetch, spacing: .zero, skipsWalkInTestHost: false)
        let approved = Box(Self.approvedPage())
        let approvedRequests = Box([URLRequest]())
        let sync = MacPublicRecipeSync(cacheURL: folder.appendingPathComponent("approved.json"), pageDelay: .zero,
                                       fetch: { request in
                                           approvedRequests.value.append(request)
                                           return approved.value
                                       }, linked: linked)
        let kitchen = MacKitchenStore(directory: folder.appendingPathComponent("kitchen"))

        await sync.refresh(store: kitchen, force: true)
        await linked.waitForWalk()
        let metadataRows = await linked.store.rowCount()
        XCTAssertEqual(metadataRows, 3)
        XCTAssertTrue(sync.catalogueRecipes.isEmpty, "linked metadata alone is never listed")
        XCTAssertFalse(fake.urls.contains { $0.contains("foodnetwork.com") }, "refresh never contacts a publisher")

        sync.noteLinkedSearch("shortcake rolls")
        await linked.waitForCompletion()
        XCTAssertEqual(fake.urls.filter { $0.contains("www.foodnetwork.com") }.count, MacLinkedSourceCatalogue.perSearchBudget)
        XCTAssertEqual(sync.catalogueRecipes.count, 2)
        let entry = try XCTUnwrap(sync.catalogueRecipes.first)
        XCTAssertEqual(entry.linkedLocal, true)
        XCTAssertEqual(entry.recipe.sourceName, "Food Network")
        XCTAssertTrue(entry.recipe.sourceURL?.hasPrefix("https://www.foodnetwork.com/recipes/rolls-") == true)
        XCTAssertEqual(entry.recipe.instructions.count, 3)
        XCTAssertEqual(entry.recipe.collectionSavedByUser, false)
        XCTAssertNil(entry.recipe.imageData, "list rows keep photo bytes on disk")
        let shown = try XCTUnwrap(URL(string: entry.recipe.imageURL ?? ""))
        XCTAssertTrue(shown.isFileURL, "the photo shown is the local verified copy")
        XCTAssertNotNil(LinkedPhotoVerifier.verifiedJPEG(try Data(contentsOf: shown)))
        // Not written into the approved-originals cache or the kitchen library.
        let cache = try String(contentsOf: folder.appendingPathComponent("approved.json"), encoding: .utf8)
        XCTAssertFalse(cache.contains(entry.catalogueID))
        XCTAssertFalse(kitchen.recipes.contains { $0.sourceURL == entry.recipe.sourceURL })
        for request in approvedRequests.value {
            XCTAssertEqual(request.url?.host, "api.sowensstudios.com")
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Stocked-Key"))
        }

        // Browsing the Shared Catalogue completes the remaining due row.
        sync.noteLinkedBrowse()
        await linked.waitForCompletion()
        XCTAssertEqual(sync.catalogueRecipes.count, 3)
        sync.noteLinkedSearch("rolls")
        await linked.waitForCompletion()

        // A managed tombstone on the approved route removes the completed recipe and its photo.
        let withdrawnID = entry.catalogueID
        approved.value = Self.approvedPage(withdrawn: [withdrawnID])
        await sync.refresh(store: kitchen, force: true)
        XCTAssertFalse(sync.catalogueRecipes.contains { $0.catalogueID == withdrawnID })
        XCTAssertEqual(sync.catalogueRecipes.count, 2)
        let photo = linked.store.photoFile(for: withdrawnID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(photo).path))
    }

    // Imported recipes go to the shared catalogue as facts and credit only; pages that are not
    // complete recipes are not shared.
    func testImportedRecipeBecomesFactsOnlyCreditedCatalogueRow() throws {
        func draft(_ url: String, attribution: String, steps: [String], ingredients: [String]) -> RecipeDraft {
            RecipeDraft(title: "Chicken Tacos",
                        summary: "Publisher prose that must never be shared.",
                        source: HarvestSource(url: url, canonicalURL: nil, host: URL(string: url)?.host ?? "",
                                              author: nil, attribution: attribution),
                        image: RecipeImage(originalURL: "https://www.averiecooks.com/wp-content/uploads/tacos.jpg", localPath: nil),
                        ingredientSections: [IngredientSection(name: nil, items: ingredients.map {
                            IngredientItem(raw: $0, quantity: nil, quantityText: nil, unit: nil, name: $0, preparation: nil, notes: nil)
                        })],
                        instructionSections: [InstructionSection(name: nil, steps: steps)],
                        servings: 4, parser: "test", sourceFingerprint: url)
        }
        let tacos = draft("https://www.averiecooks.com/chicken-tacos/", attribution: "Averie Cooks",
                          steps: ["Season the chicken.", "Cook and serve."], ingredients: ["1 lb chicken", "8 tortillas", "1 lime"])
        let row = try XCTUnwrap(HarvestCloudSync.linkedPayload(for: tacos))
        XCTAssertEqual(row["contentMode"] as? String, "linked")
        XCTAssertEqual(row["id"] as? String, LinkedSourcePolicy.canonicalKey("https://www.averiecooks.com/chicken-tacos/"))
        XCTAssertEqual(row["attribution"] as? String, "Averie Cooks")
        XCTAssertEqual(row["rightsStatus"] as? String, "unverified")
        XCTAssertEqual((row["ingredients"] as? [[String: Any]])?.count, 3)
        for key in ["instructions", "description", "image", "imageURL", "imageAttribution", "photoJPEG"] {
            XCTAssertNil(row[key], "\(key) must never leave the Mac in a linked row")
        }
        // The Worker and devices accept exactly this shape.
        let encoded = try JSONSerialization.data(withJSONObject: row)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let accepted = try XCTUnwrap(LinkedCataloguePage.row(decoded), "devices accept the shared row")
        XCTAssertEqual(accepted.attribution, "Averie Cooks")

        let blogPost = draft("https://www.averiecooks.com/calm-yourself-with-natural-supplements/", attribution: "Averie Cooks",
                             steps: [], ingredients: ["chamomile"])
        XCTAssertNil(HarvestCloudSync.linkedPayload(for: blogPost), "a page that is not a recipe is not shared")
        let lan = draft("https://nas.local/tacos", attribution: "Home", steps: ["Cook."], ingredients: ["a", "b"])
        XCTAssertNil(HarvestCloudSync.linkedPayload(for: lan))
        let foodNetwork = draft("https://www.foodnetwork.com/recipes/tacos-1", attribution: "Bobby Flay",
                                steps: ["Cook."], ingredients: ["a", "b"])
        XCTAssertEqual(HarvestCloudSync.linkedPayload(for: foodNetwork)?["attribution"] as? String, "Food Network")
    }
}


extension MacLinkedSourceCatalogueTests {
    func testQueueReviewPersistsIngredientAmountsAndRejectsStaleEdits() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = folder.appendingPathComponent("verified.jpg")
        try F.jpeg(width: 800, height: 600).write(to: photo)
        let source = "https://www.allrecipes.com/recipe/review-rolls/"
        let file = folder.appendingPathComponent("drafts.json")
        let store = RecipeStore(fileURL: file)
        let draft = RecipeDraft(title: "Dinner Rolls", source: .init(url: source, canonicalURL: nil,
            host: "www.allrecipes.com", author: nil, attribution: "Allrecipes"),
            image: .init(originalURL: "https://www.allrecipes.com/images/review-rolls.jpg", localPath: photo.path),
            ingredientSections: [.init(name: "Dough", items: [.init(raw: "2 cups flour")])],
            instructionSections: [.init(name: nil, steps: ["Mix."])], parser: "fixture", sourceFingerprint: source)
        let original = try await store.upsert(draft)
        var edited = original
        edited.title = "Dinner Rolls With Rye"
        edited.ingredientSections[0].items[0] = .init(raw: "1½ cups rye flour", quantityText: "1½ cups", name: "rye flour")
        let saved = try await store.saveQueueReview(edited, expectedUpdatedAt: original.updatedAt)
        let reopened = try await RecipeStore(fileURL: file).recipe(id: saved.id)
        XCTAssertEqual(reopened?.title, "Dinner Rolls With Rye")
        XCTAssertEqual(reopened?.ingredientSections.first?.items.first?.quantityText, "1½ cups")
        XCTAssertEqual(reopened?.ingredientSections.first?.items.first?.name, "rye flour")
        XCTAssertEqual(reopened?.instructionSections.first?.steps, ["Mix."])
        XCTAssertEqual(reopened?.image?.localPath, photo.path)
        XCTAssertEqual(reopened?.source.url, source)
        do {
            _ = try await store.saveQueueReview(original, expectedUpdatedAt: original.updatedAt)
            XCTFail("An older editor should not overwrite a saved review.")
        } catch {
            let reread = try await store.recipe(id: saved.id)
            XCTAssertEqual(reread?.title, "Dinner Rolls With Rye")
        }
    }

    func testBatchSendsOnlySelectedVerifiedDraftsAndRetainsTheRest() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let photo = folder.appendingPathComponent("verified.jpg")
        try F.jpeg(width: 800, height: 600).write(to: photo)
        func draft(_ slug: String, photoPath: String? = nil) -> RecipeDraft {
            let url = "https://www.allrecipes.com/recipe/" + slug
            return RecipeDraft(title: slug.replacingOccurrences(of: "-", with: " "), summary: "",
                source: HarvestSource(url: url, canonicalURL: nil, host: "www.allrecipes.com",
                                      author: nil, attribution: "Allrecipes"),
                image: RecipeImage(originalURL: "https://www.allrecipes.com/images/" + slug + ".jpg", localPath: photoPath),
                ingredientSections: [IngredientSection(name: nil, items: ["2 cups flour", "1 cup water"].map {
                    IngredientItem(raw: $0, quantity: nil, quantityText: nil, unit: nil,
                                   name: $0, preparation: nil, notes: nil)
                })],
                instructionSections: [InstructionSection(name: nil, steps: ["Mix."])],
                servings: 2, parser: "fixture", sourceFingerprint: url)
        }
        XCTAssertNil(HarvestCloudSync.verifiedLinkedPayload(for: draft("missing-photo")))
        let first = draft("first-rolls", photoPath: photo.path)
        let late = draft("late-rolls", photoPath: photo.path)
        let incomplete = draft("needs-photo")
        XCTAssertNotNil(HarvestCloudSync.verifiedLinkedPayload(for: first))
        let firstID = try XCTUnwrap(LinkedSourcePolicy.canonicalKey(first.source.url))
        let lateID = try XCTUnwrap(LinkedSourcePolicy.canonicalKey(late.source.url))
        let incompleteID = try XCTUnwrap(LinkedSourcePolicy.canonicalKey(incomplete.source.url))
        let model = HarvestModel(pathsOverride: AppPaths.live(root: folder))
        model.recipes = [first, incomplete]
        model.queueLinkedShare(first.id, catalogueID: firstID)
        model.queueLinkedShare(incomplete.id, catalogueID: incompleteID)
        var sent: [String] = []
        let sentSelection = expectation(description: "selected complete recipe gets sent")
        model.linkedPublisherOverride = { [weak model] body in
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rows = try XCTUnwrap(payload["recipes"] as? [[String: Any]])
            sent += rows.compactMap { $0["id"] as? String }
            model?.recipes.append(late)
            model?.queueLinkedShare(late.id, catalogueID: lateID)
            sentSelection.fulfill()
            return rows.count
        }
        model.publishLinkedShares(only: [first.id, incomplete.id])
        await fulfillment(of: [sentSelection], timeout: 3)
        while model.isPublishingLinked { await Task.yield() }
        XCTAssertEqual(sent, [firstID])
        XCTAssertEqual(model.pendingLinkedShareCount, 2)
        XCTAssertNil(model.linkedShares[incomplete.id]?.sharedAt)
        XCTAssertNil(model.linkedShares[late.id]?.sharedAt)
    }
}

extension MacLinkedSourceCatalogueTests {
    func testMobileReviewContinuesPastAnEmptyFilteredPageAndDeduplicates() async throws {
        let cursor = "pending:2026-12-10T04:00:00.000Z:11111111-1111-4111-8111-111111111111"
        let id = UUID()
        let link = "https://www.allrecipes.com/recipe/example"
        var requests: [String?] = []
        let links = try await HarvestCloudSync.pendingMobileLinks { got in
            requests.append(got)
            let first = got == nil
            let row: [String: Any] = [
                "submissionId": id.uuidString,
                "recipe": first ? ["contentMode": "original"] : ["contentMode": "linked", "sourceURL": link]
            ]
            return try JSONSerialization.data(withJSONObject: [
                "recipes": first ? [row] : [row, row],
                "nextCursor": first ? cursor as Any : NSNull()
            ])
        }
        XCTAssertEqual(requests, [nil, cursor])
        XCTAssertEqual(links.map(\.id), [id])
        XCTAssertEqual(links.first?.sourceURL.absoluteString, link)
    }

    func testMobileReviewRejectsRepeatedCursor() async throws {
        var requests = 0
        do {
            _ = try await HarvestCloudSync.pendingMobileLinks { _ in
                requests += 1
                return Data(#"{"recipes":[],"nextCursor":"repeated"}"#.utf8)
            }
            XCTFail("Repeated cursor should not return an empty success.")
        } catch MacServiceError.malformedResponse(_) {
            XCTAssertEqual(requests, 2)
        }
    }
}

extension MacLinkedSourceCatalogueTests {
    func testPrivateBatchSavesCompleteRecipeWithPhotoInHouseholdPayload() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let photo = folder.appendingPathComponent("verified.jpg")
        let original = F.jpeg(width: 1_920, height: 1_920)
        XCTAssertGreaterThan(original.count, MacHouseholdSync.maxSyncedImageBytes)
        try original.write(to: photo)
        func draft(_ suffix: String, path: String?, steps: [String] = ["Mix gently.", "Bake until golden."]) -> RecipeDraft {
            let url = "https://www.allrecipes.com/recipe/" + suffix
            return RecipeDraft(title: "Dinner Rolls", source: .init(url: url, canonicalURL: nil,
                host: "www.allrecipes.com", author: nil, attribution: "Allrecipes"),
                image: .init(originalURL: "https://www.allrecipes.com/images/rolls.jpg", localPath: path),
                ingredientSections: [.init(name: "Dough", items: [
                    .init(raw: "1½ cups rye flour", quantityText: "1½ cups", name: "rye flour"),
                    .init(raw: "1 cup water", quantityText: "1 cup", name: "water")
                ])], instructionSections: [.init(name: nil, steps: steps)], servings: 2,
                parser: "fixture", sourceFingerprint: url)
        }
        let valid = draft("private-rolls", path: photo.path)
        let missingPhoto = draft("no-photo", path: nil)
        let missingMethod = draft("no-method", path: photo.path, steps: [])
        let stale = draft("stale", path: photo.path)
        let store = MacKitchenStore(directory: folder.appendingPathComponent("kitchen"))
        let result = await MacHarvestBridge.addReviewedPrivately([valid, missingPhoto, missingMethod, stale], to: store) { rows in
            Set(rows.filter { $0.id != stale.id }.map(\.id))
        }
        XCTAssertEqual(result.added, 1)
        XCTAssertEqual(result.keptForReview, 3)
        XCTAssertFalse(result.writeFailed)
        let stored = try XCTUnwrap(store.recipes.first)
        XCTAssertEqual(stored.id, valid.id)
        XCTAssertEqual(stored.ingredients.first?.amount, "1½ cups")
        XCTAssertEqual(stored.instructions, ["Mix gently.", "Bake until golden."])
        XCTAssertEqual(stored.attributedSourceURL, valid.source.url)
        XCTAssertNil(stored.sourceURL)
        XCTAssertEqual(stored.portableSource?.catalogueSharingApproved, false)
        XCTAssertFalse(MacRecipeImagePolicy.isPublicImport(stored))
        XCTAssertNil(stored.imageURL)
        let wire = try XCTUnwrap(MacHouseholdSync.userRecipeDict(stored))
        let arrived = try JSONDecoder().decode(UserRecipe.self, from: JSONSerialization.data(withJSONObject: wire))
        let receivedPhoto = try XCTUnwrap(arrived.imageData)
        XCTAssertLessThanOrEqual(receivedPhoto.count, MacHouseholdSync.maxSyncedImageBytes)
        XCTAssertTrue(MacRecipeImagePolicy.isVerifiedCatalogueImage(receivedPhoto))
        XCTAssertEqual(arrived.instructions, stored.instructions)
        XCTAssertEqual(arrived.ingredients.first?.amount, "1½ cups")
        let duplicateSourceWithNewID = draft("private-rolls", path: photo.path)
        let repeatResult = await MacHarvestBridge.addReviewedPrivately([valid, duplicateSourceWithNewID], to: store)
        XCTAssertEqual(repeatResult.existing, 2)
        XCTAssertEqual(store.recipes.count, 1)
    }
}

extension MacLinkedSourceCatalogueTests {
    func testOaklynReviewBuildsFullCatalogPayloadWithoutPrivateNotes() throws {
        var row = MacInterchangeRecipe()
        row.title = "Dinner Rolls"
        row.sourceURL = "https://example.com/recipes/dinner-rolls"
        row.sourceName = "Sample Kitchen"
        row.author = "Example Author"
        row.imageURL = "https://example.com/photos/dinner-rolls.jpg"
        row.ingredients = ["1½ cups flour", "1 cup water"]
        row.instructions = ["Mix the dough.", "Bake until golden."]
        row.privateNotes = "Never publish this note"
        let photo = try F.jpeg(width: 800, height: 600)
        let draft = try HarvestCloudSync.reviewedInboxDraft(row)
        // No license / permission reference is required (removed 2026-12-16).
        XCTAssertNoThrow(try HarvestCloudSync.reviewedCatalogueBody(draft, rightsReference: "", originalPhoto: photo))
        XCTAssertThrowsError(try HarvestCloudSync.reviewedCatalogueBody(draft, rightsReference: "Example License", originalPhoto: Data()))
        let prepared = try HarvestCloudSync.reviewedCatalogueBody(draft, rightsReference: "Example License", originalPhoto: photo)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: prepared.body) as? [String: Any])
        let recipe = try XCTUnwrap(json["recipe"] as? [String: Any])
        XCTAssertEqual(recipe["instructions"] as? [String], row.instructions)
        XCTAssertEqual((recipe["ingredients"] as? [[String: String]])?.first?["amount"], "1½ cups")
        XCTAssertNotNil(Data(base64Encoded: try XCTUnwrap(json["photoJPEG"] as? String)))
        XCTAssertFalse(String(decoding: prepared.body, as: UTF8.self).contains(row.privateNotes))
    }
}

extension MacLinkedSourceCatalogueTests {
    func testAlreadySavedQueueIdentityMatchesCanonicalSourceNotTitle() throws {
        let stored = try XCTUnwrap(MacLocalCatalogueProjection.sourceIdentity("https://example.org/recipe/rolls"))
        func draft(_ url: String, canonical: String? = nil) -> RecipeDraft {
            RecipeDraft(title: "Dinner Rolls", source: .init(url: url, canonicalURL: canonical,
                host: "example.org", author: nil, attribution: "Example"),
                ingredientSections: [], instructionSections: [], parser: "fixture", sourceFingerprint: url)
        }
        XCTAssertTrue(HarvestModel.matchesSavedImporterSource(
            draft("https://www.example.org/recipe/rolls/?utm_source=promo"), known: [stored]))
        XCTAssertTrue(HarvestModel.matchesSavedImporterSource(
            draft("https://example.org/short", canonical: "https://example.org/recipe/rolls"), known: [stored]))
        XCTAssertFalse(HarvestModel.matchesSavedImporterSource(
            draft("https://example.org/recipe/vegan-rolls"), known: [stored]))
        XCTAssertFalse(HarvestModel.matchesSavedImporterSource(
            draft("https://example.org/recipe/rolls?variant=vegan"), known: [stored]))
    }
}

extension MacLinkedSourceCatalogueTests {
    func testQueueScanModesAndFiveHundredLimit() {
        XCTAssertTrue(RecipeQueueScanMode.previous.usesHistory)
        XCTAssertFalse(RecipeQueueScanMode.previous.scansLive)
        XCTAssertTrue(RecipeQueueScanMode.live.scansLive)
        XCTAssertFalse(RecipeQueueScanMode.live.usesHistory)
        XCTAssertEqual(RecipeQueueScanMode.goal(requested: 500, capacity: 2000), 500)
        XCTAssertEqual(RecipeQueueScanMode.goal(requested: 700, capacity: 2000), 500)
        XCTAssertEqual(RecipeQueueScanMode.goal(requested: 500, capacity: 170), 170)
        XCTAssertEqual(RecipeQueueScanMode.goal(requested: 500, capacity: 0), 0)
        let a = "https://a.example/recipe/first", b = "https://a.example/recipe/second"
        let c = "https://b.example/recipe/third"
        XCTAssertEqual(RecipeQueueScanMode.roundRobinForImport([a, b, a, c]), [a, c, b])

    }

    func testPreviousScansRetainUsableOlderReports() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        func writeReport(_ key: String, second: Double, url: String?) throws {
            let links = url.map { [DiscoveredLink(url: $0, title: nil, imageURL: nil)] } ?? []
            let report = DiscoveryReport(sourceID: key, sourceName: key, startedAt: origin,
                finishedAt: origin.addingTimeInterval(second), workingSeed: nil, candidates: links,
                confirmed: links, rejected: [], unverified: [], notes: [])
            try JSONCoding.encoder().encode(report).write(to: folder.appendingPathComponent("\(key)-\(second).json"))
        }
        try writeReport("enabled", second: 10, url: "https://example.org/recipe/older")
        try writeReport("enabled", second: 20, url: "https://example.org/recipe/newer")
        try writeReport("enabled", second: 30, url: nil)
        try writeReport("disabled", second: 40, url: "https://example.org/recipe/excluded")
        let result = RecipeQueueScanMode.savedReports(in: folder, sourceIDs: ["enabled"])
        XCTAssertEqual(result.flatMap(\.confirmed).map(\.url),
                       ["https://example.org/recipe/newer", "https://example.org/recipe/older"])
    }
}

extension MacLinkedSourceCatalogueTests {
    func testFinishedQueueLinksStayGoneWhenRescannedOrRestored() throws {
        let finished = "https://example.org/recipe/stew"
        let finishedAlias = "https://www.example.org/recipe/stew/?utm_medium=scan"
        let newVariant = "https://example.org/recipe/stew?variant=vegan"
        let pending = "https://example.net/new-recipe"
        let known = Set([try XCTUnwrap(MacLocalCatalogueProjection.sourceIdentity(finished))])
        let oldQueue = "\(finished),\(newVariant)\n\(finishedAlias)\n\(pending)\nnot-a-link"
        let remaining = "\(newVariant)\n\(pending)\nnot-a-link"
        XCTAssertEqual(HarvestModel.retiringRepresentedQueueLinks(oldQueue, sources: known), remaining)
        XCTAssertEqual(HarvestModel.retiringRepresentedQueueLinks(remaining, sources: known), remaining)
        XCTAssertEqual(HarvestModel.retiringRepresentedQueueLinks(finishedAlias, sources: known), "")
        let rediscovered = [finished, newVariant, finishedAlias, pending]
        XCTAssertEqual(rediscovered.filter { !HarvestModel.isRepresentedQueueSource($0, sources: known) },
                       [newVariant, pending])
    }
}
