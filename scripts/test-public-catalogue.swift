// Standalone smoke harness: compile with the production Models.swift,
// MacSharedTypes.swift, KitchenMetrics.swift, MacBuildConfig.swift and
// MacPublicRecipeSync.swift. Only transport/store are fakes; no network or account data.
import Foundation

@MainActor final class MacKitchenStore {
    var recipes: [UserRecipe] = [UserRecipe(title: "Private saved recipe")]
}

private actor FixtureTransport {
    var responses: [Data] = []
    var cursors: [String?] = []

    func feed(_ pages: [Data]) { responses = pages }
    func observedCursors() -> [String?] { cursors }
    func get(_ request: URLRequest) throws -> Data {
        precondition(request.httpMethod == "GET" && !request.httpShouldHandleCookies)
        precondition(request.allHTTPHeaderFields?.isEmpty ?? true)
        guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            preconditionFailure("missing URL")
        }
        precondition(parts.scheme == "https" && parts.host == "api.sowensstudios.com")
        precondition(parts.path == "/stocked/harvest/approved-recipes")
        precondition(parts.queryItems?.first?.value == "100")
        cursors.append(parts.queryItems?.first(where: { $0.name == "cursor" })?.value)
        guard !responses.isEmpty else { throw URLError(.notConnectedToInternet) }
        return responses.removeFirst()
    }
}

@main @MainActor struct CatalogueSmokeTests {
    static func main() async throws {
        let row: [String: Any] = ["id": "legacy-slug", "title": "Soup", "sourceURL": "https://publisher.example/soup",
            "image": "/harvest/img/soup.jpg", "attribution": "Original publisher", "instructions": ["Simmer"],
            "ingredients": [["name": "Water", "amount": "1 cup"]], "storedAt": "2026-09-02T00:00:00.000Z"]
        func page(_ rows: [[String: Any]], complete: Bool? = true, cursor: String? = nil) throws -> Data {
            var object: [String: Any] = ["recipes": rows]
            if let complete { object["complete"] = complete }
            if let cursor { object["nextCursor"] = cursor }
            return try JSONSerialization.data(withJSONObject: object)
        }
        let data = try page([row])
        let a = try MacPublicRecipePage.decode(data, baseURL: "https://worker.example")
        let b = try MacPublicRecipePage.decode(data, baseURL: "https://worker.example")
        precondition(a.recipes.count == 1 && a.recipes[0].id == b.recipes[0].id)
        precondition(a.recipes[0].imageURL == "https://worker.example/harvest/img/soup.jpg")
        precondition(a.recipes[0].sourceName == "Original publisher" && a.recipes[0].imageData == nil)
        for (key, value) in [("title", "  "), ("sourceURL", "https://user:password@publisher.example/r"),
                              ("image", "https://user:password@publisher.example/i")] {
            var invalid = row; invalid[key] = value
            let rejected = try MacPublicRecipePage.decode(page([invalid]), baseURL: "https://worker.example")
            precondition(rejected.recipes.isEmpty && rejected.rejectedCount == 1)
        }
        for key in ["ingredients", "instructions"] {
            var invalid = row; invalid[key] = []
            let rejected = try MacPublicRecipePage.decode(page([invalid]), baseURL: "https://worker.example")
            precondition(rejected.recipes.isEmpty)
        }
        var messy = row
        messy["title"] = " Soup \n"
        messy["instructions"] = [" ", " Simmer \n"]
        messy["ingredients"] = [["name":"  Water ", "amount":" 1 cup "], ["name":" "]]
        messy["tags"] = [" Soup ", "soup", "", "Quick"]
        messy["servings"] = 2000
        let cleaned = try MacPublicRecipePage.decode(page([messy]), baseURL: "https://worker.example").recipes[0]
        precondition(cleaned.title == "Soup" && cleaned.instructions == ["Simmer"])
        precondition(cleaned.ingredients.count == 1 && cleaned.ingredients[0].name == "Water")
        precondition(cleaned.tags == ["Soup", "Quick"] && cleaned.servings == 1000)
        do {
            _ = try MacPublicRecipePage.decode(page(Array(repeating: row, count: 101)), baseURL:"https://worker.example")
            preconditionFailure("Oversized paginated result accepted")
        } catch {}
        let legacy = try MacPublicRecipePage.decode(page(Array(repeating: row, count: 101), complete:nil), baseURL:"https://worker.example")
        precondition(legacy.recipes.count == 101)
        var upper = a.recipes[0], lower = a.recipes[0]
        upper.sourceURL = "https://publisher.example/Recipe?name=A"
        lower.sourceURL = "https://publisher.example/recipe?name=a"
        precondition(MacPublicRecipePage.identity(upper) != MacPublicRecipePage.identity(lower))
        var privateRow = row
        privateRow["sourceURL"] = ""
        let privatePage = try MacPublicRecipePage.decode(page([privateRow]), baseURL: "https://worker.example")
        precondition(privatePage.recipes.isEmpty)
        var tracked = a.recipes[0]
        tracked.sourceURL = "https://publisher.example/soup/?utm_source=test#section"
        precondition(MacPublicRecipePage.identity(tracked) == MacPublicRecipePage.identity(a.recipes[0]))

        let k1 = String(repeating: "a", count: 64)
        let k2 = String(repeating: "b", count: 64)
        let k3 = String(repeating: "c", count: 64)
        let digest = String(repeating: "d", count: 64)
        let version1 = "11111111-1111-1111-1111-111111111111"
        let version2 = "22222222-2222-2222-2222-222222222222"
        let version3 = "33333333-3333-3333-3333-333333333333"
        func managedRow(_ id: String, name: String) -> [String: Any] {
            var result = row
            result.removeValue(forKey: "image")
            result["id"] = id
            result["sourceURL"] = "https://publisher.example/" + name
            result["title"] = name
            result["imageURL"] = MacApprovedCataloguePage.photoPrefix + id + "/" + digest + ".jpg"
            result["prepTime"] = "5 min"
            result["cookTime"] = "7 min"
            result["totalTime"] = "12 min"
            result["imageAttribution"] = "Licensed photo credit"
            return result
        }
        func managed(_ rows: [[String: Any]], revision: String? = version1,
                     cursor: String? = nil, withdrawn: [String] = [],
                     kind: String = "managed-v1") throws -> Data {
            let envelope: [String: Any] = ["version": 2, "schemaVersion": 2, "catalogueKind": kind,
                "catalogueRevision": revision as Any? ?? NSNull(), "count": rows.count, "recipes": rows,
                "complete": cursor == nil, "nextCursor": cursor as Any? ?? NSNull(), "withdrawnRecipeIDs": withdrawn]
            return try JSONSerialization.data(withJSONObject: envelope)
        }
        func reject(_ input: Data, after: String? = nil) {
            do { _ = try MacApprovedCataloguePage.decode(input, after: after); preconditionFailure("invalid page accepted") }
            catch {}
        }
        let first = managedRow(k1, name: "Soup")
        let second = managedRow(k2, name: "Stew")
        let third = managedRow(k3, name: "Bread")
        var fake = first
        fake["imageURL"] = "https://example.org/fake.jpg"
        reject(try managed([fake]))
        fake["imageURL"] = MacApprovedCataloguePage.photoPrefix + k2 + "/" + digest + ".jpg"
        reject(try managed([fake]))
        reject(try managed([first], kind: "legacy"))
        reject(try managed([first], withdrawn: [k1]))
        reject(try managed([first], cursor: k2))
        reject(try managed([first]), after: k1)
        reject(try managed([first], revision: nil))
        let virgin = try MacApprovedCataloguePage.decode(managed([], revision: nil), after: nil)
        precondition(virgin.entries.isEmpty && virgin.nextCursor == nil)
        let committed = try MacApprovedCataloguePage.decode(managed([first]), after: nil).entries[0]
        precondition(committed.totalTime == "12 min" && committed.recipe.cookTime == "7 min")
        precondition(committed.recipe.imageAttribution == "Licensed photo credit")

        let transport = FixtureTransport()
        let store = MacKitchenStore()
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let cache = temp.appendingPathComponent("approved.json")
        let sync = MacPublicRecipeSync(cacheURL: cache, pageDelay: .zero, fetch: { try await transport.get($0) })
        await transport.feed([try managed([first], cursor: k1)])
        await sync.refresh(store: store, maxPages: 1)
        precondition(sync.lastCompleteCount == nil && sync.catalogueRecipes.map(\.id) == [k1])
        precondition(sync.catalogueRecipes.first?.recipe.belongsToMyCollection == false)

        let restarted = MacPublicRecipeSync(cacheURL: cache, pageDelay: .zero, fetch: { try await transport.get($0) })
        await transport.feed([try managed([first], cursor: k1), try managed([second])])
        await restarted.refresh(store: store, maxPages: 1)
        precondition(restarted.lastCompleteCount == 2 && restarted.catalogueRecipes.map(\.id) == [k1, k2])
        let requested = await transport.observedCursors()
        precondition(requested == [nil, nil, k1])
        precondition(store.recipes.count == 1 && store.recipes[0].title == "Private saved recipe")

        // Tombstones from the first page immediately remove a recipe even if a later
        // request fails, and a restart keeps the deletion durably.
        await transport.feed([try managed([], revision: version2, cursor: k1, withdrawn: [k1])])
        await restarted.refresh(store: store, maxPages: 2)
        precondition(restarted.status.contains("incomplete") && restarted.catalogueRecipes.map(\.id) == [k2])
        let retried = MacPublicRecipeSync(cacheURL: cache, pageDelay: .zero, fetch: { try await transport.get($0) })
        await retried.refresh(store: store, maxPages: 1)
        precondition(retried.catalogueRecipes.map(\.id) == [k2])

        // Changed revision mid-walk cannot commit rows or discard the old valid snapshot.
        await transport.feed([try managed([], revision: version2, cursor: k1, withdrawn: [k1]),
            try managed([third], revision: version3)])
        await retried.refresh(store: store, maxPages: 1)
        precondition(retried.status.contains("incomplete") && retried.catalogueRecipes.map(\.id) == [k2])
        await transport.feed([try managed([third], revision: version3)])
        await retried.refresh(store: store, maxPages: 2)
        precondition(retried.lastCompleteCount == 1 && retried.catalogueRecipes.map(\.id) == [k3])
        print("Mac approved catalogue offline transport, metadata, persistence, cursor, revision and withdrawal checks passed")
    }
}
