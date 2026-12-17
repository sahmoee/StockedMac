// LinkedSourceCompletion.swift — on-device completion of linked shared-catalogue recipes.
//
// The managed shared catalogue can describe a publisher recipe whose rights Stocked has not
// cleared as a *linked* row: facts and provenance only (title, ingredient list, times,
// servings, categories, the publisher page URL and credit). It never carries the publisher's
// directions or photo. These rows arrive from the keyless managed route
// `/stocked/harvest/linked-recipes` (catalogueKind "managed-linked-v1"), which uses the same
// id space, cursor contract and tombstones as `/stocked/harvest/approved-recipes`.
//
// A linked row is never shown by itself. This device fills it in by reading that one
// publisher page (validated host, https, no cookies, no credentials, no cache, bounded size
// and time), taking the directions and photo from its schema.org Recipe data, verifying the
// photo decodes as a real image, and keeping the result in its own local store. Only then does
// the recipe appear, like any other, with the publisher credited and its optional source link.
// Fill-in happens three ways, each bounded: a search completes up to 2 matches; browsing the
// catalogue completes up to 4 more; and a slow background fill (one page per interval) runs
// only while the device is on unmetered Wi-Fi/Ethernet, on power, and not in Low Power Mode.
//
// Storage is separate from everything else: not the approved-originals cache, not the
// recipe database, not household sync, not iCloud backups (excluded from backup). Managed
// tombstones from either route delete the metadata, the completed content and the photo,
// and keep the id from coming back. Nothing here ever writes to the server.
//
// This file is shared verbatim by Stocked (iOS) and Stocked for Mac. It uses Foundation,
// CryptoKit and ImageIO only; each app adds a small adapter for its own recipe model.

import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import Network

// MARK: - Policy

nonisolated enum LinkedSourcePolicy {
    nonisolated struct Publisher: Sendable, Equatable {
        /// The credit a row must carry. nil: any credit the curated catalogue row names.
        let name: String?
        let pageHosts: Set<String>
        /// nil: the photo's own public https host, with no redirect to another host.
        let imageHosts: Set<String>?

        func credits(_ attribution: String) -> Bool {
            if let name { return attribution == name }
            return !attribution.isEmpty
        }

        func allowsImage(host: String) -> Bool {
            if let imageHosts { return imageHosts.contains(host) }
            return LinkedSourcePolicy.isPublicHost(host)
        }

        func imageRedirectHosts(for url: URL) -> Set<String> {
            imageHosts ?? Set([url.host?.lowercased()].compactMap { $0 })
        }
    }

    /// Publishers with a fixed credit and photo CDN. Any other public recipe site in the curated
    /// catalogue is read the same way, limited to its own host (and its www twin).
    static let publishers: [Publisher] = [
        Publisher(name: "Food Network",
                  pageHosts: ["www.foodnetwork.com", "foodnetwork.com"],
                  imageHosts: ["food.fnr.sndimg.com"]),
    ]

    static func publisher(forHost raw: String) -> Publisher? {
        let host = raw.lowercased()
        if let known = publishers.first(where: { $0.pageHosts.contains(host) }) { return known }
        guard isPublicHost(host) else { return nil }
        let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return Publisher(name: nil, pageHosts: [bare, "www." + bare], imageHosts: nil)
    }

    /// A public DNS name: letters, digits, dots and hyphens, at least one dot, no IP literal and
    /// no local, private or reserved suffix. Devices never read a LAN address for a recipe.
    static func isPublicHost(_ host: String) -> Bool {
        let host = host.lowercased()
        guard (4...253).contains(host.count), host.contains("."), !host.hasPrefix("."), !host.hasSuffix("."),
              !host.contains(".."),
              host.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "." || $0 == "-" })
        else { return false }
        let labels = host.split(separator: ".")
        guard labels.allSatisfy({ !$0.hasPrefix("-") && !$0.hasSuffix("-") && $0.count <= 63 }),
              let last = labels.last, last.count >= 2, last.contains(where: { $0.isLetter }) else { return false }
        let reserved = ["local", "localhost", "internal", "intranet", "lan", "home", "corp", "test", "invalid",
                        "example", "arpa", "onion", "localdomain", "home.arpa"]
        return !reserved.contains(where: { host == $0 || host.hasSuffix("." + $0) })
    }

    static let catalogueKind = "managed-linked-v1"
    static let routePath = "/stocked/harvest/linked-recipes"
    static let maxPageBytes = 2 * 1024 * 1024
    static let maxPublisherHTMLBytes = 3 * 1024 * 1024
    static let maxPublisherImageBytes = 6 * 1024 * 1024
    static let publisherTimeout: TimeInterval = 12

    static func validID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Strict https publisher page URL: no credentials, default port, a public host and no query
    /// string. Returns the URL without its fragment.
    static func pageURL(_ raw: String) -> (url: URL, publisher: Publisher)? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 2048,
              var parts = URLComponents(string: text),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443,
              let host = parts.host?.lowercased(),
              parts.percentEncodedQuery == nil || parts.percentEncodedQuery == "",
              let publisher = publisher(forHost: host) else { return nil }
        parts.scheme = "https"
        parts.host = host
        parts.port = nil
        parts.fragment = nil
        parts.percentEncodedQuery = nil
        guard let url = parts.url else { return nil }
        return (url, publisher)
    }

    /// The managed catalogue identity: SHA-256 of "source:" + canonical URL, matching the
    /// reconciliation and managed writer (lower-cased, https, no query, trailing "/" removed).
    static func canonicalKey(_ raw: String) -> String? {
        guard let page = pageURL(raw),
              let parts = URLComponents(url: page.url, resolvingAgainstBaseURL: false),
              let host = parts.host else { return nil }
        let path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        var canonical = "https://" + host + path
        while canonical.hasSuffix("/") { canonical.removeLast() }
        canonical = canonical.lowercased()
        return SHA256.hash(data: Data(("source:" + canonical).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func imageURL(_ raw: String, publisher: Publisher) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 2048, let parts = URLComponents(string: text),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443,
              let host = parts.host?.lowercased(), publisher.allowsImage(host: host),
              let url = parts.url else { return nil }
        let token = url.path.lowercased()
        let branding = ["logo", "favicon", "app-icon", "placeholder", "default-og", "og-default",
                        "/editorial/homepage/fn-feature."]
        return branding.contains(where: token.contains) ? nil : url
    }
}

// MARK: - Linked rows

nonisolated struct LinkedCatalogueRow: Codable, Sendable, Hashable {
    var id: String
    var title: String
    var sourceURL: String
    var attribution: String
    var ingredients: [String]
    var categories: [String]
    var tags: [String]
    var cuisine: String
    var prepTime: String
    var cookTime: String
    var servings: Int?

    var searchText: String {
        ([title, cuisine, attribution] + categories + tags + ingredients).joined(separator: " ").lowercased()
    }

    func matches(_ query: String) -> Bool {
        let tokens = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard !tokens.isEmpty else { return false }
        let text = searchText
        return tokens.allSatisfy(text.contains)
    }
}

nonisolated struct LinkedCataloguePage: Sendable {
    let revision: String?
    let nextCursor: String?
    let rows: [LinkedCatalogueRow]
    let withdrawn: [String]
    let rejected: Int

    /// Validates one managed-linked page. Page structure, ids and cursor must be exact (a bad
    /// page throws). An individual row that is not a valid linked row is skipped and counted.
    static func decode(_ data: Data, after cursor: String?) throws -> Self {
        let malformed = URLError(.cannotDecodeContentData)
        guard data.count <= LinkedSourcePolicy.maxPageBytes,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["version"] as? Int == 2, object["schemaVersion"] as? Int == 2,
              object["catalogueKind"] as? String == LinkedSourcePolicy.catalogueKind,
              let raw = object["recipes"] as? [[String: Any]],
              let withdrawals = object["withdrawnRecipeIDs"] as? [String],
              withdrawals.count <= 100, raw.count <= 100 - withdrawals.count,
              object["count"] as? Int == raw.count, let complete = object["complete"] as? Bool else { throw malformed }
        let revision = object["catalogueRevision"] as? String
        guard revision.map({ UUID(uuidString: $0) != nil }) ?? (object["catalogueRevision"] is NSNull) else { throw malformed }
        let rowIDs = raw.compactMap { $0["id"] as? String }
        let ids = rowIDs + withdrawals
        guard rowIDs.count == raw.count, Set(ids).count == ids.count,
              ids.allSatisfy({ LinkedSourcePolicy.validID($0) && $0 > (cursor ?? "") }) else { throw malformed }
        let next = object["nextCursor"] as? String
        guard complete ? object["nextCursor"] is NSNull : (next != nil && next == ids.max()) else { throw malformed }
        let rows = raw.compactMap(row)
        return Self(revision: revision, nextCursor: complete ? nil : next, rows: rows,
                    withdrawn: withdrawals, rejected: raw.count - rows.count)
    }

    static func row(_ object: [String: Any]) -> LinkedCatalogueRow? {
        func text(_ key: String, max: Int) -> String {
            String(((object[key] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(max))
        }
        func list(_ key: String) -> [String] {
            var seen = Set<String>()
            return ((object[key] as? [String]) ?? []).prefix(40)
                .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100)) }
                .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        }
        // A linked row must not carry publisher content. A row that does is not a linked row.
        let carriesContent = ["instructions", "description", "imageURL", "image", "imageAttribution"].contains { key in
            if let s = object[key] as? String { return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if let a = object[key] as? [Any] { return !a.isEmpty }
            return object[key] != nil && !(object[key] is NSNull)
        }
        guard object["contentMode"] as? String == "linked", !carriesContent,
              let id = object["id"] as? String, LinkedSourcePolicy.validID(id),
              let source = object["sourceURL"] as? String,
              let page = LinkedSourcePolicy.pageURL(source),
              LinkedSourcePolicy.canonicalKey(source) == id else { return nil }
        let pageURL = page.url, publisher = page.publisher
        let title = text("title", max: 500)
        let attribution = text("attribution", max: 200)
        guard !title.isEmpty, publisher.credits(attribution) else { return nil }
        let ingredients: [String] = ((object["ingredients"] as? [Any]) ?? []).prefix(150).compactMap { item in
            if let line = item as? String {
                let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
                return clean.isEmpty ? nil : String(clean.prefix(500))
            }
            guard let dict = item as? [String: Any] else { return nil }
            let name = ((dict["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let amount = ((dict["amount"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            return String((amount.isEmpty ? name : amount + " " + name).prefix(500))
        }
        guard !ingredients.isEmpty else { return nil }
        let servings = (object["servings"] as? Int).flatMap { (1...1000).contains($0) ? $0 : nil }
        return LinkedCatalogueRow(id: id, title: title, sourceURL: pageURL.absoluteString, attribution: attribution,
                                  ingredients: ingredients, categories: list("categories"), tags: list("tags"),
                                  cuisine: text("cuisine", max: 100), prepTime: text("prepTime", max: 60),
                                  cookTime: text("cookTime", max: 60), servings: servings)
    }
}

// MARK: - Publisher page parsing (schema.org Recipe JSON-LD)

nonisolated enum LinkedRecipePageParser {
    nonisolated struct Result: Sendable, Equatable {
        var steps: [String]
        var images: [String]
    }

    static func parse(html: String) -> Result? {
        guard let regex = try? NSRegularExpression(
            pattern: #"<script[^>]*type\s*=\s*["']application/ld\+json["'][^>]*>([\s\S]*?)</script>"#,
            options: [.caseInsensitive]) else { return nil }
        let range = NSRange(html.startIndex..., in: html)
        for match in regex.matches(in: html, range: range).prefix(20) {
            guard let r = Range(match.range(at: 1), in: html),
                  let data = html[r].trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                  data.count <= 1_000_000,
                  let json = try? JSONSerialization.jsonObject(with: data),
                  let node = recipe(in: json, depth: 0) else { continue }
            let steps = Array(instructions(node["recipeInstructions"], depth: 0).prefix(200))
            let images = Array(imageURLs(node["image"], depth: 0).prefix(10))
            return Result(steps: steps, images: images)
        }
        return nil
    }

    private static func recipe(in value: Any, depth: Int) -> [String: Any]? {
        guard depth < 8 else { return nil }
        if let dict = value as? [String: Any] {
            let type = dict["@type"]
            let types = (type as? [String]) ?? [(type as? String) ?? ""]
            if types.contains(where: { $0.caseInsensitiveCompare("Recipe") == .orderedSame }) { return dict }
            if let graph = dict["@graph"] { return recipe(in: graph, depth: depth + 1) }
        } else if let array = value as? [Any] {
            for item in array.prefix(100) { if let found = recipe(in: item, depth: depth + 1) { return found } }
        }
        return nil
    }

    private static func instructions(_ value: Any?, depth: Int) -> [String] {
        guard depth < 6, let value else { return [] }
        if let s = value as? String {
            return s.components(separatedBy: .newlines).map(clean).filter { !$0.isEmpty }
        }
        if let dict = value as? [String: Any] {
            if let list = dict["itemListElement"] { return instructions(list, depth: depth + 1) }
            let text = clean((dict["text"] as? String) ?? (dict["name"] as? String) ?? "")
            return text.isEmpty ? [] : [text]
        }
        if let array = value as? [Any] {
            return array.prefix(300).flatMap { instructions($0, depth: depth + 1) }
        }
        return []
    }

    private static func imageURLs(_ value: Any?, depth: Int) -> [String] {
        guard depth < 4, let value else { return [] }
        if let s = value as? String { return [s] }
        if let array = value as? [Any] { return array.prefix(20).flatMap { imageURLs($0, depth: depth + 1) } }
        if let dict = value as? [String: Any] {
            return imageURLs(dict["url"] ?? dict["contentUrl"], depth: depth + 1)
        }
        return []
    }

    static func clean(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        s = s.htmlEntitiesDecoded
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return String(s.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4000))
    }
}

// MARK: - Photo verification

nonisolated enum LinkedPhotoVerifier {
    /// Returns a re-encoded JPEG (longest side ≤ 1600 px) only when the bytes decode as a real
    /// photo at least `minSide` px on each side with a sane aspect ratio.
    static func verifiedJPEG(_ data: Data, minSide: Int = 300) -> Data? {
        guard data.count >= 4096,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              min(width, height) >= minSide,
              Double(max(width, height)) / Double(max(1, min(width, height))) <= 3 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length > 0 else { return nil }
        return output as Data
    }
}

// MARK: - Network (no cookies, no credentials, no cache, bounded)

nonisolated struct LinkedFetchResponse: Sendable {
    let finalURL: URL
    let status: Int
    let mimeType: String?
    let data: Data
}

/// `allowedHosts` limits redirects and the final URL; an empty set allows no redirect at all.
typealias LinkedFetch = @Sendable (_ request: URLRequest, _ maxBytes: Int, _ allowedHosts: Set<String>) async throws -> LinkedFetchResponse

nonisolated enum LinkedSourceTransport {
    static func request(_ url: URL, accept: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(accept, forHTTPHeaderField: "Accept")
        return request
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpMaximumConnectionsPerHost = 1
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    static let live: LinkedFetch = { request, maxBytes, allowedHosts in
        let guardDelegate = RedirectGuard(allowedHosts: allowedHosts)
        let (stream, response) = try await session.bytes(for: request, delegate: guardDelegate)
        guard let http = response as? HTTPURLResponse, let final = http.url else {
            stream.task.cancel()
            throw URLError(.badServerResponse)
        }
        if response.expectedContentLength > Int64(maxBytes) {
            stream.task.cancel()
            throw URLError(.dataLengthExceedsMaximum)
        }
        var data = Data()
        for try await byte in stream {
            guard data.count < maxBytes else {
                stream.task.cancel()
                throw URLError(.dataLengthExceedsMaximum)
            }
            data.append(byte)
        }
        return LinkedFetchResponse(finalURL: final, status: http.statusCode, mimeType: http.mimeType, data: data)
    }

    nonisolated final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
        let allowedHosts: Set<String>
        init(allowedHosts: Set<String>) { self.allowedHosts = allowedHosts }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let url = request.url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
                  let host = url.host?.lowercased(), allowedHosts.contains(host) else {
                completionHandler(nil)
                return
            }
            var next = request
            next.httpShouldHandleCookies = false
            next.setValue(nil, forHTTPHeaderField: "Cookie")
            next.setValue(nil, forHTTPHeaderField: "Authorization")
            completionHandler(next)
        }
    }
}

// MARK: - Local store (separate from every other store)

nonisolated struct LinkedCompletion: Codable, Sendable, Equatable {
    var id: String
    var steps: [String]
    var photoURL: String
    var completedAt: Date
}

nonisolated struct LinkedCompletedRecipe: Sendable {
    let row: LinkedCatalogueRow
    let completion: LinkedCompletion
    let photo: Data
}

actor LinkedSourceStore {
    nonisolated struct Attempt: Codable, Sendable, Equatable {
        var count = 0
        var nextAt = Date.distantPast
        var terminal = false
    }

    nonisolated private struct State: Codable {
        var revision: String?
        var rows: [String: LinkedCatalogueRow] = [:]
        var tombstones: Set<String> = []
        var approved: Set<String> = []
        var completed: [String: LinkedCompletion] = [:]
        var attempts: [String: Attempt] = [:]
        /// Last complete walk. A failed walk only sets `lastWalkAttemptAt`, so it is retried soon.
        var lastWalkAt: Date?
        var lastWalkAttemptAt: Date?
    }

    static let maxRows = 20_000
    static let maxAttempts = 3

    private let directory: URL?
    private var state = State()
    private var loaded = false

    init(directory: URL?) { self.directory = directory }

    static func defaultDirectory(folder: String) -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent("LinkedSourceCompletion", isDirectory: true)
    }

    private var stateURL: URL? { directory?.appendingPathComponent("state.v1.json") }
    private func photoURL(_ id: String) -> URL? { photoFile(for: id) }
    /// Location of a completed recipe's verified photo inside this store.
    nonisolated func photoFile(for id: String) -> URL? {
        LinkedSourcePolicy.validID(id) ? directory?.appendingPathComponent("photos/\(id).jpg") : nil
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let url = stateURL, let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(State.self, from: data) else { return }
        state = decoded
    }

    private func save() {
        guard let directory, let url = stateURL, let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: directory.appendingPathComponent("photos", isDirectory: true),
                                                 withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var folder = directory
        try? folder.setResourceValues(values)
    }

    // Metadata

    /// Replaces the linked metadata after a complete walk. Completed content survives only for
    /// rows that are still present, unchanged in source, and not withdrawn.
    func replaceMetadata(_ rows: [LinkedCatalogueRow], revision: String?, at date: Date = Date()) {
        loadIfNeeded()
        var next: [String: LinkedCatalogueRow] = [:]
        for row in rows.prefix(Self.maxRows) where !state.tombstones.contains(row.id) { next[row.id] = row }
        for id in Array(state.completed.keys) where next[id] == nil || next[id]?.sourceURL != state.rows[id]?.sourceURL {
            removeContent(id)
        }
        state.rows = next
        state.attempts = state.attempts.filter { next[$0.key] != nil }
        state.revision = revision
        state.lastWalkAt = date
        save()
    }

    func noteWalkAttempt(at date: Date = Date()) { loadIfNeeded(); state.lastWalkAttemptAt = date; save() }
    func lastWalkAt() -> Date? { loadIfNeeded(); return state.lastWalkAt }
    func lastWalkAttemptAt() -> Date? { loadIfNeeded(); return state.lastWalkAttemptAt }

    /// Managed tombstones from either route. Deletes metadata, completed content and photo.
    @discardableResult
    func withdraw(_ ids: [String]) -> Bool {
        loadIfNeeded()
        var changed = false
        for id in ids where LinkedSourcePolicy.validID(id) {
            if state.tombstones.insert(id).inserted { changed = true }
            if state.rows.removeValue(forKey: id) != nil { changed = true }
            if state.completed[id] != nil { removeContent(id); changed = true }
            state.attempts[id] = nil
        }
        if changed { save() }
        return changed
    }

    /// Ids served as full approved originals. A linked row for the same page is not shown.
    @discardableResult
    func noteApproved(_ ids: [String]) -> Bool {
        loadIfNeeded()
        let new = Set(ids.filter(LinkedSourcePolicy.validID)).subtracting(state.approved)
        guard !new.isEmpty else { return false }
        state.approved.formUnion(new)
        var removed = false
        for id in new where state.completed[id] != nil { removeContent(id); removed = true }
        state.attempts = state.attempts.filter { !new.contains($0.key) }
        save()
        return removed
    }

    private func removeContent(_ id: String) {
        state.completed[id] = nil
        if let url = photoURL(id) { try? FileManager.default.removeItem(at: url) }
    }

    func row(_ id: String) -> LinkedCatalogueRow? { loadIfNeeded(); return state.rows[id] }
    func rowCount() -> Int { loadIfNeeded(); return state.rows.count }

    /// Linked rows that may be read now (any row when `query` is nil): not completed, not
    /// approved, not withdrawn, not given up on, and past their retry time.
    func dueCandidates(matching query: String?, limit: Int, now: Date = Date()) -> [LinkedCatalogueRow] {
        loadIfNeeded()
        guard limit > 0 else { return [] }
        let query = query ?? ""
        return state.rows.values
            .filter { row in
                state.completed[row.id] == nil && !state.approved.contains(row.id) && !state.tombstones.contains(row.id)
                    && (state.attempts[row.id].map { !$0.terminal && $0.nextAt <= now } ?? true)
                    && (query.isEmpty || row.matches(query))
            }
            .sorted { a, b in
                let q = query.lowercased()
                let pa = !q.isEmpty && a.title.lowercased().hasPrefix(q), pb = !q.isEmpty && b.title.lowercased().hasPrefix(q)
                return pa != pb ? pa : a.title < b.title
            }
            .prefix(limit).map { $0 }
    }

    // Completion results

    func recordSuccess(id: String, steps: [String], photoURL source: String, jpeg: Data, at date: Date = Date()) {
        loadIfNeeded()
        guard state.rows[id] != nil, !state.tombstones.contains(id), !state.approved.contains(id),
              !steps.isEmpty, let url = photoURL(id), let directory else { return }
        do {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("photos", isDirectory: true),
                                                    withIntermediateDirectories: true)
            try jpeg.write(to: url, options: .atomic)
        } catch { return }
        state.completed[id] = LinkedCompletion(id: id, steps: steps, photoURL: source, completedAt: date)
        state.attempts[id] = nil
        save()
    }

    /// Retryable failures back off (15 min, 1 h, 4 h); a page without directions or a usable
    /// photo counts double. After `maxAttempts` the row stays hidden.
    func recordFailure(id: String, retryable: Bool, at date: Date = Date()) {
        loadIfNeeded()
        guard state.rows[id] != nil else { return }
        var attempt = state.attempts[id] ?? Attempt()
        attempt.count += retryable ? 1 : 2
        attempt.terminal = attempt.count >= Self.maxAttempts
        attempt.nextAt = date.addingTimeInterval(15 * 60 * pow(4, Double(max(0, attempt.count - 1))))
        state.attempts[id] = attempt
        save()
    }

    func attempt(_ id: String) -> Attempt? { loadIfNeeded(); return state.attempts[id] }
    func isCompleted(_ id: String) -> Bool { loadIfNeeded(); return state.completed[id] != nil }
    func isWithdrawn(_ id: String) -> Bool { loadIfNeeded(); return state.tombstones.contains(id) }

    /// Only recipes with both directions and a verified photo on disk.
    /// `includePhotoBytes: false` checks the photo file without reading it; lists show it by file URL.
    func completedRecipes(matching query: String? = nil, limit: Int = .max,
                          includePhotoBytes: Bool = true) -> [LinkedCompletedRecipe] {
        loadIfNeeded()
        var out: [LinkedCompletedRecipe] = []
        for (id, completion) in state.completed.sorted(by: { $0.key < $1.key }) {
            guard out.count < limit, let row = state.rows[id], !state.tombstones.contains(id),
                  !state.approved.contains(id), !completion.steps.isEmpty else { continue }
            if let query, !row.matches(query) { continue }
            guard let url = photoURL(id) else { continue }
            let photo = includePhotoBytes ? (try? Data(contentsOf: url)) ?? Data() : Data()
            let size = includePhotoBytes ? photo.count : (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size > 0 else { continue }
            out.append(LinkedCompletedRecipe(row: row, completion: completion, photo: photo))
        }
        return out
    }
}

// MARK: - Completion (one validated publisher page at a time)

actor LinkedSourceCompleter {
    private let store: LinkedSourceStore
    private let fetch: LinkedFetch
    private let spacing: Duration
    private var inFlight: Set<String> = []
    private var lastRequestAt: [String: ContinuousClock.Instant] = [:]

    init(store: LinkedSourceStore, fetch: @escaping LinkedFetch = LinkedSourceTransport.live,
         spacing: Duration = .seconds(2)) {
        self.store = store
        self.fetch = fetch
        self.spacing = spacing
    }

    /// Completes the given rows, serially. Returns the ids that are now complete.
    func complete(_ rows: [LinkedCatalogueRow]) async -> [String] {
        var done: [String] = []
        for row in rows where inFlight.insert(row.id).inserted {
            defer { inFlight.remove(row.id) }
            if Task.isCancelled { break }
            switch await completeOne(row) {
            case .success: done.append(row.id)
            case .retryable: await store.recordFailure(id: row.id, retryable: true)
            case .unusable: await store.recordFailure(id: row.id, retryable: false)
            }
        }
        return done
    }

    nonisolated enum Outcome: Sendable { case success, retryable, unusable }

    private func pace(_ host: String) async {
        if let last = lastRequestAt[host] {
            let wait = last.advanced(by: spacing) - ContinuousClock.now
            if wait > .zero { try? await Task.sleep(for: wait) }
        }
        lastRequestAt[host] = ContinuousClock.now
    }

    private func completeOne(_ row: LinkedCatalogueRow) async -> Outcome {
        guard let target = LinkedSourcePolicy.pageURL(row.sourceURL),
              LinkedSourcePolicy.canonicalKey(row.sourceURL) == row.id,
              await store.row(row.id) != nil else { return .unusable }
        let pageURL = target.url, publisher = target.publisher
        let page: LinkedFetchResponse
        do {
            await pace(pageURL.host ?? "")
            page = try await fetch(LinkedSourceTransport.request(pageURL, accept: "text/html,application/xhtml+xml",
                                                                 timeout: LinkedSourcePolicy.publisherTimeout),
                                   LinkedSourcePolicy.maxPublisherHTMLBytes, publisher.pageHosts)
        } catch { return .retryable }
        guard page.finalURL.scheme?.lowercased() == "https",
              let finalHost = page.finalURL.host?.lowercased(), publisher.pageHosts.contains(finalHost) else { return .unusable }
        guard page.status == 200 else { return (page.status == 404 || page.status == 410) ? .unusable : .retryable }
        guard (page.mimeType ?? "").lowercased().contains("html"),
              let html = String(data: page.data, encoding: .utf8) ?? String(data: page.data, encoding: .isoLatin1),
              let parsed = LinkedRecipePageParser.parse(html: html), !parsed.steps.isEmpty else { return .unusable }
        for candidate in parsed.images.compactMap({ LinkedSourcePolicy.imageURL($0, publisher: publisher) }).prefix(3) {
            guard !Task.isCancelled else { return .retryable }
            do {
                await pace(candidate.host ?? "")
                let image = try await fetch(LinkedSourceTransport.request(candidate, accept: "image/jpeg,image/png,image/webp,image/*;q=0.8",
                                                                          timeout: LinkedSourcePolicy.publisherTimeout),
                                            LinkedSourcePolicy.maxPublisherImageBytes, publisher.imageRedirectHosts(for: candidate))
                guard image.status == 200, image.finalURL.scheme?.lowercased() == "https",
                      let host = image.finalURL.host?.lowercased(),
                      publisher.imageRedirectHosts(for: candidate).contains(host), publisher.allowsImage(host: host),
                      (image.mimeType ?? "").lowercased().hasPrefix("image/"),
                      let jpeg = LinkedPhotoVerifier.verifiedJPEG(image.data) else { continue }
                await store.recordSuccess(id: row.id, steps: parsed.steps, photoURL: candidate.absoluteString, jpeg: jpeg)
                return await store.isCompleted(row.id) ? .success : .unusable
            } catch { continue }
        }
        return .unusable
    }
}

// MARK: - Managed-linked catalogue walk (keyless Stocked API only)

nonisolated enum LinkedCatalogueWalker {
    /// Walks the complete linked route. Tombstones are applied as soon as each page is valid;
    /// metadata is replaced only after the final page. A missing route (404) changes nothing.
    @discardableResult
    static func walk(origin: URL, store: LinkedSourceStore, fetch: LinkedFetch = LinkedSourceTransport.live,
                     maxPages: Int = LinkedSourceStore.maxRows / 100, pageDelay: Duration = .milliseconds(500)) async throws -> Int {
        guard var base = URLComponents(url: origin, resolvingAgainstBaseURL: false),
              base.scheme == "https", base.user == nil, base.password == nil, base.host != nil else { throw URLError(.badURL) }
        base.path = LinkedSourcePolicy.routePath
        await store.noteWalkAttempt()
        var cursor: String?
        var rows: [LinkedCatalogueRow] = []
        var revision: String?
        for index in 0..<maxPages {
            try Task.checkCancellation()
            var parts = base
            parts.queryItems = [URLQueryItem(name: "pageSize", value: "100")]
            let pinnedEdition = revision.flatMap { value in
                UUID(uuidString: value)?.uuidString.lowercased() == value ? value : nil
            }
            if cursor == nil || pinnedEdition != nil {
                parts.queryItems?.append(URLQueryItem(name: "protocol", value: "edition-v1"))
            }
            if let cursor { parts.queryItems?.append(URLQueryItem(name: "cursor", value: cursor)) }
            if let pinnedEdition { parts.queryItems?.append(URLQueryItem(name: "edition", value: pinnedEdition)) }
            guard let url = parts.url else { throw URLError(.badURL) }
            let response = try await readPage(url, fetch: fetch)
            if index == 0, response.status == 404 { return 0 }
            guard response.status == 200, response.finalURL == url,
                  response.mimeType?.lowercased() == "application/json" else { throw URLError(.badServerResponse) }
            let page = try LinkedCataloguePage.decode(response.data, after: cursor)
            if index > 0, page.revision != revision { throw URLError(.cannotDecodeContentData) }
            revision = page.revision
            if !page.withdrawn.isEmpty { await store.withdraw(page.withdrawn) }
            rows += page.rows
            guard let next = page.nextCursor else {
                await store.replaceMetadata(rows, revision: revision)
                return rows.count
            }
            cursor = next
            try await Task.sleep(for: pageDelay)
        }
        throw URLError(.dataLengthExceedsMaximum)
    }

    /// A transient page failure retries the exact pinned URL. HTTP 409, 429
    /// and identity/format problems never mix pages or bypass service limits.
    private static func readPage(_ url: URL, fetch: LinkedFetch) async throws -> LinkedFetchResponse {
        let request = LinkedSourceTransport.request(url, accept: "application/json", timeout: 20)
        for attempt in 0...2 {
            try Task.checkCancellation()
            do {
                let result = try await fetch(request, LinkedSourcePolicy.maxPageBytes, [])
                if attempt == 2 || ![500, 502, 503, 504].contains(result.status) { return result }
            } catch let error as URLError where attempt < 2 &&
                [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed].contains(error.code) {
                // Data and cursor are untouched until a complete response is validated.
            }
            try await Task.sleep(for: .milliseconds(attempt == 0 ? 250 : 500))
        }
        throw URLError(.badServerResponse)
    }
}

// MARK: - Fill-in scheduling (browse budget + slow background fill)

/// Current network path, kept up to date by NWPathMonitor. "Unmetered" means satisfied, not
/// expensive (cellular/hotspot), not constrained (Low Data Mode), over Wi-Fi or wired Ethernet.
nonisolated final class LinkedNetworkMonitor: @unchecked Sendable {
    static let shared = LinkedNetworkMonitor()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var unmetered = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied && !path.isExpensive && !path.isConstrained
                && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            self?.lock.withLock { self?.unmetered = ok }
        }
        monitor.start(queue: DispatchQueue(label: "stocked.linked.network", qos: .utility))
    }

    var isUnmetered: Bool { lock.withLock { unmetered } }
}

/// One page per `interval`, only while `conditions()` holds, until nothing is due. Stops itself
/// when the store has nothing left to fill and can be restarted when new metadata arrives.
actor LinkedBackgroundFill {
    private let store: LinkedSourceStore
    private let completer: LinkedSourceCompleter
    private let interval: Duration
    private let conditions: @Sendable () async -> Bool
    private var task: Task<Void, Never>?
    private(set) var completedCount = 0
    var onCompleted: (@Sendable (String) async -> Void)?

    init(store: LinkedSourceStore, completer: LinkedSourceCompleter, interval: Duration = .seconds(30),
         conditions: @escaping @Sendable () async -> Bool) {
        self.store = store
        self.completer = completer
        self.interval = interval
        self.conditions = conditions
    }

    func setOnCompleted(_ handler: @escaping @Sendable (String) async -> Void) { onCompleted = handler }
    var isRunning: Bool { task != nil }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            await self?.run()
        }
    }

    func stop() { task?.cancel(); task = nil }

    private func run() async {
        defer { task = nil }
        while !Task.isCancelled {
            if await conditions() {
                let due = await store.dueCandidates(matching: nil, limit: 1)
                guard let row = due.first else { return }
                let done = await completer.complete([row])
                completedCount += done.count
                if let id = done.first, let onCompleted { await onCompleted(id) }
            }
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }
}
