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
        XCTAssertNotNil(LinkedPhotoVerifier.verifiedJPEG(try XCTUnwrap(entry.recipe.imageData)))
        XCTAssertEqual(URL(string: entry.recipe.imageURL ?? "")?.isFileURL, true, "the photo shown is the local verified copy")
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
}
