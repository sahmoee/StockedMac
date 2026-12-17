import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Stocked

/// Synthetic fixtures only. No test here reaches a network, a publisher or the Stocked API:
/// every fetch goes through `FakePublisher`, which records each request it receives.
final class LinkedSourceCompletionTests: XCTestCase {
    static let page = "https://www.foodnetwork.com/recipes/strawberry-shortcake-rolls-18944336"
    // sha256("source:" + canonical URL), computed independently with the reconciliation's Python key().
    static let id = "5ff4cf0c3ef8ef8de8cb287bd6d71120958484177d6130a748ea1c8bf053150c"
    static let photo = "https://food.fnr.sndimg.com/content/dam/images/food/fullset/2026/rolls.jpg"

    private var folder: URL!

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("linked-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: Fixtures

    static func row(id: String = LinkedSourceCompletionTests.id, source: String = LinkedSourceCompletionTests.page, extra: String = "") -> String {
        """
        {"contentMode":"linked","id":"\(id)","title":"Strawberry Shortcake Rolls","sourceURL":"\(source)",
         "attribution":"Food Network","rightsStatus":"unverified",
         "ingredients":[{"name":"1 cup whole milk","amount":""},{"name":"2 large eggs","amount":""},{"name":"flour","amount":"4 cups"}],
         "categories":["Brunch"],"tags":["Dessert"],"cuisine":"","cookTime":"1 hr","servings":12\(extra)}
        """
    }

    static func pageJSON(rows: [String], withdrawn: [String] = [], complete: Bool = true, next: String? = nil,
                         revision: String = "6f7da8c2-6307-48c6-a154-7764cbc4c44e") -> Data {
        let nextJSON = next.map { "\"\($0)\"" } ?? "null"
        let w = withdrawn.map { "\"\($0)\"" }.joined(separator: ",")
        return Data("""
        {"version":2,"schemaVersion":2,"catalogueKind":"managed-linked-v1","recipes":[\(rows.joined(separator: ","))],
         "withdrawnRecipeIDs":[\(w)],"count":\(rows.count),"complete":\(complete),"catalogueRevision":"\(revision)",
         "nextCursor":\(nextJSON)}
        """.utf8)
    }

    static func publisherHTML(steps: Bool = true, image: String? = LinkedSourceCompletionTests.photo) -> String {
        let instructions = steps ? """
        "recipeInstructions":[{"@type":"HowToSection","name":"Dough","itemListElement":[
          {"@type":"HowToStep","text":"Warm the milk &amp; sugar."},{"@type":"HowToStep","text":"<p>Knead for 5 minutes.</p>"}]},
          {"@type":"HowToStep","text":"Bake until golden."}],
        """ : ""
        let imageJSON = image.map { #""image":{"@type":"ImageObject","url":"\#($0)"},"# } ?? ""
        return """
        <html><head><script type="application/ld+json">{"@context":"https://schema.org","@graph":[
          {"@type":"WebPage","name":"x"},{"@type":["Recipe"],"name":"Rolls",\(imageJSON)\(instructions)"recipeYield":"12"}]}</script></head></html>
        """
    }

    static func jpeg(width: Int, height: Int) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for y in stride(from: 0, to: height, by: 8) {
            for x in stride(from: 0, to: width, by: 8) {
                context.setFillColor(red: CGFloat(x % 255) / 255, green: CGFloat(y % 255) / 255, blue: 0.4, alpha: 1)
                context.fill(CGRect(x: x, y: y, width: 8, height: 8))
            }
        }
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, context.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    final class FakePublisher: @unchecked Sendable {
        struct Reply { var status = 200; var mime = "text/html"; var data = Data(); var finalURL: URL? = nil; var error: Error? = nil }
        private let lock = NSLock()
        private var replies: [String: Reply] = [:]
        private(set) var requests: [(URLRequest, Int, Set<String>)] = []
        func set(_ url: String, _ reply: Reply) { lock.withLock { replies[url] = reply } }
        var fetch: LinkedFetch {
            { request, max, hosts in
                let reply: Reply? = self.lock.withLock {
                    self.requests.append((request, max, hosts))
                    return self.replies[request.url!.absoluteString]
                }
                guard let reply else { throw URLError(.cannotConnectToHost) }
                if let error = reply.error { throw error }
                return LinkedFetchResponse(finalURL: reply.finalURL ?? request.url!, status: reply.status,
                                           mimeType: reply.mime, data: reply.data)
            }
        }
        var urls: [String] { lock.withLock { requests.map { $0.0.url!.absoluteString } } }
    }

    static func store(_ rows: [String], in folder: URL) async throws -> LinkedSourceStore {
        let store = LinkedSourceStore(directory: folder)
        let page = try LinkedCataloguePage.decode(pageJSON(rows: rows), after: nil)
        await store.replaceMetadata(page.rows, revision: page.revision)
        return store
    }

    private func seededStore(_ rows: [String] = [row()]) async throws -> LinkedSourceStore {
        try await Self.store(rows, in: folder)
    }

    private func seeded(_ store: LinkedSourceStore) async throws -> LinkedCatalogueRow {
        let row = await store.row(Self.id)
        return try XCTUnwrap(row)
    }

    private func goodPublisher() -> FakePublisher {
        let fake = FakePublisher()
        fake.set(Self.page, .init(data: Data(Self.publisherHTML().utf8)))
        fake.set(Self.photo, .init(mime: "image/jpeg", data: Self.jpeg(width: 900, height: 600)))
        return fake
    }

    // MARK: Identity and validation

    func testCanonicalKeyMatchesManagedIdentity() throws {
        XCTAssertEqual(LinkedSourcePolicy.canonicalKey(Self.page), Self.id)
        XCTAssertEqual(LinkedSourcePolicy.canonicalKey(Self.page + "/"), Self.id)
        XCTAssertEqual(LinkedSourcePolicy.canonicalKey("HTTPS://WWW.FoodNetwork.com/recipes/Strawberry-Shortcake-Rolls-18944336#top"), Self.id)
        XCTAssertNil(LinkedSourcePolicy.canonicalKey("http://www.foodnetwork.com/recipes/x"))
        XCTAssertNil(LinkedSourcePolicy.canonicalKey("https://user:pw@www.foodnetwork.com/recipes/x"))
        XCTAssertNil(LinkedSourcePolicy.canonicalKey("https://www.foodnetwork.com:8443/recipes/x"))
        XCTAssertNil(LinkedSourcePolicy.canonicalKey("https://www.foodnetwork.com/recipes/x?session=abc"))
        XCTAssertNil(LinkedSourcePolicy.canonicalKey("https://evil.example.test/recipes/x"))
        XCTAssertNil(LinkedSourcePolicy.canonicalKey("https://foodnetwork.com.evil.test/recipes/x"))
        XCTAssertNil(LinkedSourcePolicy.canonicalKey("https://192.168.1.20/recipes/x"))
        XCTAssertNil(LinkedSourcePolicy.canonicalKey("https://nas.local/recipes/x"))
        XCTAssertNil(LinkedSourcePolicy.canonicalKey("https://localhost/recipes/x"))
        XCTAssertNotNil(LinkedSourcePolicy.canonicalKey("https://www.averiecooks.com/chicken-tacos/"))
        let generic = try XCTUnwrap(LinkedSourcePolicy.pageURL("https://www.averiecooks.com/chicken-tacos/")).publisher
        XCTAssertNil(generic.name)
        XCTAssertTrue(generic.credits("Averie Cooks"))
        XCTAssertFalse(generic.credits(""))
        XCTAssertEqual(generic.pageHosts, ["averiecooks.com", "www.averiecooks.com"])
        XCTAssertNotNil(LinkedSourcePolicy.imageURL("https://i0.wp.com/www.averiecooks.com/wp-content/uploads/tacos.jpg", publisher: generic))
        XCTAssertNil(LinkedSourcePolicy.imageURL("https://10.0.0.4/tacos.jpg", publisher: generic))
        XCTAssertNil(LinkedSourcePolicy.imageURL("https://www.averiecooks.com/wp-content/logo.png", publisher: generic))
        let foodNetwork = try XCTUnwrap(LinkedSourcePolicy.pageURL("https://www.foodnetwork.com/recipes/x")).publisher
        XCTAssertFalse(foodNetwork.credits("Someone Else"), "Food Network rows keep their fixed credit")
        let fn = LinkedSourcePolicy.publishers[0]
        XCTAssertNotNil(LinkedSourcePolicy.imageURL(Self.photo, publisher: fn))
        XCTAssertNil(LinkedSourcePolicy.imageURL("https://cdn.evil.test/a.jpg", publisher: fn))
        XCTAssertNil(LinkedSourcePolicy.imageURL("https://food.fnr.sndimg.com/content/dam/images/food/editorial/homepage/fn-feature.jpg", publisher: fn))
    }

    func testLinkedPageKeepsFactsOnlyAndSkipsInvalidRows() throws {
        let otherPage = "https://www.foodnetwork.com/recipes/other-1"
        let otherID = LinkedSourcePolicy.canonicalKey(otherPage)!
        let page = try LinkedCataloguePage.decode(Self.pageJSON(rows: [
            Self.row(),
            Self.row(id: otherID, source: otherPage, extra: #","instructions":["Copied publisher text"]"#),
        ]), after: nil)
        XCTAssertEqual(page.rows.count, 1)
        XCTAssertEqual(page.rejected, 1, "a row that carries publisher directions is not a linked row")
        let row = try XCTUnwrap(page.rows.first)
        XCTAssertEqual(row.id, Self.id)
        XCTAssertEqual(row.attribution, "Food Network")
        XCTAssertEqual(row.ingredients, ["1 cup whole milk", "2 large eggs", "4 cups flour"])

        // id must be the canonical key of its own sourceURL; attribution must name the publisher.
        let wrongID = String(repeating: "e", count: 64)
        XCTAssertEqual(try LinkedCataloguePage.decode(Self.pageJSON(rows: [Self.row(id: wrongID)]), after: nil).rows.count, 0)
        let foreign = "https://recipes.example.test/x"
        let foreignID = String(repeating: "f", count: 64)
        XCTAssertEqual(try LinkedCataloguePage.decode(Self.pageJSON(rows: [Self.row(id: foreignID, source: foreign)]), after: nil).rows.count, 0)
        let credit = Self.row().replacingOccurrences(of: #""attribution":"Food Network""#, with: #""attribution":"Stocked""#)
        XCTAssertEqual(try LinkedCataloguePage.decode(Self.pageJSON(rows: [credit]), after: nil).rows.count, 0)
    }

    func testLinkedPageStructureAndCursorAreStrict() {
        let wrongKind = String(data: Self.pageJSON(rows: [Self.row()]), encoding: .utf8)!
            .replacingOccurrences(of: "managed-linked-v1", with: "managed-v1")
        XCTAssertThrowsError(try LinkedCataloguePage.decode(Data(wrongKind.utf8), after: nil))
        XCTAssertThrowsError(try LinkedCataloguePage.decode(Self.pageJSON(rows: [Self.row()], complete: false, next: "0" + String(repeating: "a", count: 63)), after: nil))
        XCTAssertNoThrow(try LinkedCataloguePage.decode(Self.pageJSON(rows: [Self.row()], complete: false, next: Self.id), after: nil))
        XCTAssertThrowsError(try LinkedCataloguePage.decode(Self.pageJSON(rows: [Self.row()]), after: Self.id), "ids must follow the cursor")
    }

    func testParserReadsSchemaOrgRecipe() throws {
        let parsed = try XCTUnwrap(LinkedRecipePageParser.parse(html: Self.publisherHTML()))
        XCTAssertEqual(parsed.steps, ["Warm the milk & sugar.", "Knead for 5 minutes.", "Bake until golden."])
        XCTAssertEqual(parsed.images, [Self.photo])
        XCTAssertNil(LinkedRecipePageParser.parse(html: "<html>no recipe</html>"))
    }

    func testPhotoMustDecodeAsARealPhoto() {
        XCTAssertNotNil(LinkedPhotoVerifier.verifiedJPEG(Self.jpeg(width: 900, height: 600)))
        XCTAssertNil(LinkedPhotoVerifier.verifiedJPEG(Self.jpeg(width: 200, height: 200)), "too small")
        XCTAssertNil(LinkedPhotoVerifier.verifiedJPEG(Self.jpeg(width: 1500, height: 320)), "banner aspect")
        XCTAssertNil(LinkedPhotoVerifier.verifiedJPEG(Data(repeating: 7, count: 10_000)), "not an image")
    }

    func testTransportSendsNoCookiesCredentialsOrCache() {
        let config = LinkedSourceTransport.session.configuration
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertNil(config.urlCache)
        let request = LinkedSourceTransport.request(URL(string: Self.page)!, accept: "text/html", timeout: 12)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.timeoutInterval, 12)
    }

    // MARK: Completion

    func testCompletionStoresDirectionsAndVerifiedPhotoLocally() async throws {
        let store = try await seededStore()
        let fake = goodPublisher()
        let done = await LinkedSourceCompleter(store: store, fetch: fake.fetch, spacing: .zero).complete([try await seeded(store)])
        XCTAssertEqual(done, [Self.id])
        XCTAssertEqual(fake.urls, [Self.page, Self.photo])
        for (request, max, hosts) in fake.requests {
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertLessThanOrEqual(max, LinkedSourcePolicy.maxPublisherImageBytes)
            XCTAssertTrue(hosts.isSubset(of: ["www.foodnetwork.com", "foodnetwork.com", "food.fnr.sndimg.com"]))
        }
        let completed = await store.completedRecipes()
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(completed.first?.completion.steps.count, 3)
        XCTAssertEqual(completed.first?.completion.photoURL, Self.photo)
        XCTAssertNotNil(LinkedPhotoVerifier.verifiedJPEG(try XCTUnwrap(completed.first?.photo)))
    }

    func testItemsWithoutDirectionsOrUsablePhotoStayHidden() async throws {
        for (html, image) in [(Self.publisherHTML(steps: false), Self.jpeg(width: 900, height: 600)),
                              (Self.publisherHTML(image: nil), Self.jpeg(width: 900, height: 600)),
                              (Self.publisherHTML(), Self.jpeg(width: 120, height: 120)),
                              (Self.publisherHTML(image: "https://cdn.evil.test/a.jpg"), Self.jpeg(width: 900, height: 600))] {
            try? FileManager.default.removeItem(at: folder)
            let store = try await seededStore()
            let fake = FakePublisher()
            fake.set(Self.page, .init(data: Data(html.utf8)))
            fake.set(Self.photo, .init(mime: "image/jpeg", data: image))
            let done = await LinkedSourceCompleter(store: store, fetch: fake.fetch, spacing: .zero).complete([try await seeded(store)])
            XCTAssertTrue(done.isEmpty)
            let completed = await store.completedRecipes()
            XCTAssertTrue(completed.isEmpty)
            XCTAssertFalse(fake.urls.contains("https://cdn.evil.test/a.jpg"), "never fetch a photo from a non-publisher host")
        }
    }

    func testRedirectOffPublisherIsRejected() async throws {
        let store = try await seededStore()
        let fake = goodPublisher()
        fake.set(Self.page, .init(data: Data(Self.publisherHTML().utf8), finalURL: URL(string: "https://login.example.test/sso")!))
        let done = await LinkedSourceCompleter(store: store, fetch: fake.fetch, spacing: .zero).complete([try await seeded(store)])
        XCTAssertTrue(done.isEmpty)
        XCTAssertEqual(fake.urls, [Self.page])
    }

    func testFailuresBackOffAndEventuallyStop() async throws {
        let store = try await seededStore()
        let fake = FakePublisher() // every request fails to connect
        let completer = LinkedSourceCompleter(store: store, fetch: fake.fetch, spacing: .zero)
        _ = await completer.complete([try await seeded(store)])
        let firstAttempt = await store.attempt(Self.id)
        let first = try XCTUnwrap(firstAttempt)
        XCTAssertEqual(first.count, 1)
        XCTAssertFalse(first.terminal)
        XCTAssertGreaterThan(first.nextAt, Date().addingTimeInterval(14 * 60))
        let due = await store.dueCandidates(matching: "rolls", limit: 5)
        XCTAssertTrue(due.isEmpty, "a failed row waits for its retry time")
        await store.recordFailure(id: Self.id, retryable: true)
        await store.recordFailure(id: Self.id, retryable: true)
        let lastAttempt = await store.attempt(Self.id)
        let last = try XCTUnwrap(lastAttempt)
        XCTAssertTrue(last.terminal)
        let later = await store.dueCandidates(matching: "rolls", limit: 5, now: Date().addingTimeInterval(86_400 * 30))
        XCTAssertTrue(later.isEmpty)
    }

    func testBackgroundFillRunsOnlyWhenAllowedAndStopsWhenNothingIsDue() async throws {
        let rows = (1...3).map { n -> String in
            let url = "https://www.foodnetwork.com/recipes/rolls-\(n)"
            return Self.row(id: LinkedSourcePolicy.canonicalKey(url)!, source: url)
        }
        let store = try await seededStore(rows)
        let fake = FakePublisher()
        for n in 1...3 {
            let image = "https://food.fnr.sndimg.com/rolls-\(n).jpg"
            fake.set("https://www.foodnetwork.com/recipes/rolls-\(n)", .init(data: Data(Self.publisherHTML(image: image).utf8)))
            fake.set(image, .init(mime: "image/jpeg", data: Self.jpeg(width: 700, height: 700)))
        }
        let completer = LinkedSourceCompleter(store: store, fetch: fake.fetch, spacing: .zero)

        final class Gate: @unchecked Sendable { var open = false }
        let gate = Gate()
        let fill = LinkedBackgroundFill(store: store, completer: completer, interval: .milliseconds(20),
                                        conditions: { gate.open })
        await fill.start()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(fake.urls.isEmpty, "metered network, battery or Low Power Mode: nothing is read")

        gate.open = true
        for _ in 0..<100 {
            guard await fill.isRunning else { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let running = await fill.isRunning
        XCTAssertFalse(running, "stops by itself once nothing is due")
        let completed = await store.completedRecipes()
        XCTAssertEqual(completed.count, 3)
        XCTAssertEqual(fake.urls.filter { $0.contains("www.foodnetwork.com") }.count, 3, "one page per row, no repeats")
    }

    // MARK: Withdrawals and separation

    func testWithdrawalDeletesContentAndCannotBeResurrected() async throws {
        let store = try await seededStore()
        _ = await LinkedSourceCompleter(store: store, fetch: goodPublisher().fetch, spacing: .zero).complete([try await seeded(store)])
        let photo = folder.appendingPathComponent("photos/\(Self.id).jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: photo.path))
        let changed = await store.withdraw([Self.id])
        XCTAssertTrue(changed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: photo.path))
        let afterWithdraw = await store.completedRecipes()
        XCTAssertTrue(afterWithdraw.isEmpty)
        let page = try LinkedCataloguePage.decode(Self.pageJSON(rows: [Self.row()]), after: nil)
        await store.replaceMetadata(page.rows, revision: page.revision)
        let count = await store.rowCount()
        XCTAssertEqual(count, 0, "a tombstoned id is not restored by a later walk")
        // Tombstones in a linked page are applied too.
        let withdrawnPage = try LinkedCataloguePage.decode(Self.pageJSON(rows: [], withdrawn: [Self.id]), after: nil)
        XCTAssertEqual(withdrawnPage.withdrawn, [Self.id])
    }

    func testApprovedOriginalWinsOverLinkedCompletion() async throws {
        let store = try await seededStore()
        _ = await LinkedSourceCompleter(store: store, fetch: goodPublisher().fetch, spacing: .zero).complete([try await seeded(store)])
        await store.noteApproved([Self.id])
        let completed = await store.completedRecipes()
        XCTAssertTrue(completed.isEmpty)
        let due = await store.dueCandidates(matching: "rolls", limit: 5)
        XCTAssertTrue(due.isEmpty)
    }

    func testWalkerUsesOnlyTheKeylessCatalogueRouteAndTolerates404() async throws {
        let store = LinkedSourceStore(directory: folder)
        let fake = FakePublisher()
        let origin = URL(string: "https://worker.example.test")!
        let first = "https://worker.example.test/stocked/harvest/linked-recipes?pageSize=100&protocol=edition-v1"
        fake.set(first, .init(status: 404, mime: "application/json"))
        let none = try await LinkedCatalogueWalker.walk(origin: origin, store: store, fetch: fake.fetch, pageDelay: .zero)
        XCTAssertEqual(none, 0)

        let otherPage = "https://www.foodnetwork.com/recipes/other-1"
        let otherID = LinkedSourcePolicy.canonicalKey(otherPage)!
        let (low, high) = otherID < Self.id ? (otherID, Self.id) : (Self.id, otherID)
        let lowRow = low == Self.id ? Self.row() : Self.row(id: otherID, source: otherPage)
        let highRow = high == Self.id ? Self.row() : Self.row(id: otherID, source: otherPage)
        fake.set(first, .init(mime: "application/json", data: Self.pageJSON(rows: [lowRow], complete: false, next: low)))
        fake.set(first + "&cursor=\(low)&edition=6f7da8c2-6307-48c6-a154-7764cbc4c44e", .init(mime: "application/json", data: Self.pageJSON(rows: [highRow])))
        let count = try await LinkedCatalogueWalker.walk(origin: origin, store: store, fetch: fake.fetch, pageDelay: .zero)
        XCTAssertEqual(count, 2)
        for (request, _, hosts) in fake.requests {
            XCTAssertEqual(request.url?.host, "worker.example.test")
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Stocked-Key"))
            XCTAssertTrue(hosts.isEmpty, "no redirects on the catalogue route")
        }
        XCTAssertTrue(fake.urls.last?.contains("edition=6f7da8c2-6307-48c6-a154-7764cbc4c44e") == true)
        let rows = await store.rowCount()
        XCTAssertEqual(rows, 2)
    }

    func testWalkerRetriesATransientPageWithoutChangingItsURL() async throws {
        let store = LinkedSourceStore(directory: folder)
        let origin = URL(string: "https://worker.example.test")!
        actor Attempts {
            var urls: [URL] = []
            func record(_ url: URL) -> Int { urls.append(url); return urls.count }
        }
        let attempts = Attempts()
        let data = Self.pageJSON(rows: [Self.row()])
        let fetch: LinkedFetch = { request, _, _ in
            let index = await attempts.record(request.url!)
            if index == 1 { throw URLError(.timedOut) }
            return LinkedFetchResponse(finalURL: request.url!, status: 200, mimeType: "application/json", data: data)
        }
        let count = try await LinkedCatalogueWalker.walk(origin: origin, store: store, fetch: fetch, pageDelay: .zero)
        XCTAssertEqual(count, 1)
        let seen = await attempts.urls
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(seen.first, seen.last)
    }

    func testFailedWalkIsRetriedWithoutWaitingTheFullInterval() async throws {
        let store = LinkedSourceStore(directory: folder)
        let fake = FakePublisher()
        let origin = URL(string: "https://worker.example.test")!
        fake.set("https://worker.example.test/stocked/harvest/linked-recipes?pageSize=100&protocol=edition-v1", .init(status: 500, mime: "application/json"))
        _ = try? await LinkedCatalogueWalker.walk(origin: origin, store: store, fetch: fake.fetch, pageDelay: .zero)
        let complete = await store.lastWalkAt()
        let attempted = await store.lastWalkAttemptAt()
        XCTAssertNil(complete, "only a complete walk starts the six-hour wait")
        XCTAssertNotNil(attempted)
    }
}

final class HTMLEntityDecodingTests: XCTestCase {
    func testNamedAndNumericEntitiesDecode() {
        XCTAssertEqual("Creamy Taco Corn Dip (TikTok &#8211; My Way)".htmlEntitiesDecoded,
                       "Creamy Taco Corn Dip (TikTok \u{2013} My Way)")
        XCTAssertEqual("Mom&#x2019;s &amp; Dad&rsquo;s".htmlEntitiesDecoded, "Mom\u{2019}s & Dad\u{2019}s")
        XCTAssertEqual("&amp;#8211; stays literal".htmlEntitiesDecoded, "&#8211; stays literal")
        XCTAssertEqual("No entities".htmlEntitiesDecoded, "No entities")
        XCTAssertEqual("Bad &#99999999; kept".htmlEntitiesDecoded, "Bad &#99999999; kept")
    }
}
