import Foundation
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
        fake.set("https://api.sowensstudios.com/stocked/harvest/linked-recipes?pageSize=100",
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
    func testOutboxDrainsImportQueuedDuringActivePublish() async throws {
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
        XCTAssertNotNil(HarvestCloudSync.verifiedLinkedPayload(for: first))
        let firstID = try XCTUnwrap(LinkedSourcePolicy.canonicalKey(first.source.url))
        let lateID = try XCTUnwrap(LinkedSourcePolicy.canonicalKey(late.source.url))
        let model = HarvestModel(pathsOverride: AppPaths.live(root: folder))
        model.recipes = [first]
        model.queueLinkedShare(first.id, catalogueID: firstID)
        var sent: [String] = []
        let drained = expectation(description: "second import is sent by the running publisher")
        model.linkedPublisherOverride = { [weak model] body in
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rows = try XCTUnwrap(payload["recipes"] as? [[String: Any]])
            sent += rows.compactMap { $0["id"] as? String }
            if sent.count == 1, let model {
                model.recipes.append(late)
                model.queueLinkedShare(late.id, catalogueID: lateID)
                model.publishLinkedShares()
            } else {
                drained.fulfill()
            }
            return rows.count
        }
        model.publishLinkedShares()
        await fulfillment(of: [drained], timeout: 3)
        XCTAssertEqual(sent, [firstID, lateID])
        XCTAssertEqual(model.pendingLinkedShareCount, 0)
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
