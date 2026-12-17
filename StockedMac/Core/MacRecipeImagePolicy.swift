import Foundation
import ImageIO

/// One image invariant for every recipe entry path. A URL is only a candidate; a recipe
/// has an image after the bytes have downloaded and ImageIO can decode a real photo.
nonisolated enum MacRecipeImagePolicy {
    /// Food Network's homepage fallback is a publisher branding card, not a dish photo.
    /// Match the observed asset path across its size/format renditions, never the source name.
    static func isKnownPublisherPlaceholder(_ raw: String) -> Bool {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased(),
              host == "food.fnr.sndimg.com" || host == "foodnetwork.com" || host.hasSuffix(".foodnetwork.com") else { return false }
        let path = (url.path.removingPercentEncoding ?? url.path).lowercased()
        return path.hasPrefix("/content/dam/images/food/editorial/homepage/fn-feature.")
    }

    /// Reject marketing cards, app/site branding, and page URLs accidentally emitted as
    /// artwork. CDN and Worker `/harvest/img/` assets remain valid recipe photography.
    static func isLikelyRecipeImageURL(_ raw: String, sourceURL: String? = nil) -> Bool {
        guard !isKnownPublisherPlaceholder(raw),
              let url = URL(string: raw), url.scheme?.lowercased() == "https", url.host != nil else { return false }
        if let sourceURL, URL(string: sourceURL)?.standardized == url.standardized { return false }
        let token = (url.lastPathComponent + " " + url.path).lowercased()
        let branding = ["logo", "favicon", "app-icon", "appicon", "site-icon", "default-og", "og-default", "placeholder", "stocked-social", "stocked-logo"]
        return !branding.contains { token.contains($0) }
    }

    static func isPublicImport(_ recipe: UserRecipe) -> Bool {
        guard MacPortableRecipePolicy.allowsCatalogueSharing(recipe) else { return false }
        guard let raw = recipe.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: raw), url.scheme?.lowercased() == "https",
              url.host != nil else { return false }
        return hasRequiredImage(recipe)
    }

    /// Imported images are validated before persistence. Once a recipe has a stable HTTPS
    /// source, keeping the same bytes base64-encoded inside recipes.json only duplicates
    /// hundreds of megabytes in memory. Local-only recipes still retain their bytes.
    static func hasRequiredImage(_ recipe: UserRecipe) -> Bool {
        guard !isKnownPublisherPlaceholder(recipe.imageURL ?? "") else { return false }
        if isUsable(recipe.imageData) { return true }
        guard let raw = recipe.imageURL, isLikelyRecipeImageURL(raw, sourceURL: recipe.sourceURL),
              let url = URL(string: raw) else { return false }
        return recipe.imageValidatedAt != nil
            && url.scheme?.lowercased() == "https"
            && url.host != nil
    }

    static func isUsable(_ data: Data?) -> Bool {
        guard let data, data.count > 4_096,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return hasUsableDimensions(source)
    }

    private static func hasUsableDimensions(_ source: CGImageSource) -> Bool {
        guard CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return false }
        return min(width, height) >= 120
    }

    /// Catalogue approval validates complete locally cached photo bytes without
    /// another network fetch. Decode only a bounded thumbnail to cap memory.
    static func isVerifiedCatalogueImage(_ data: Data) -> Bool {
        guard (4_097...12_000_000).contains(data.count),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              hasUsableDimensions(source),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return false }
        // ImageIO can salvage some truncated JPEGs and still report complete.
        if (CGImageSourceGetType(source) as String?) == "public.jpeg",
           !data.suffix(2).elementsEqual([0xFF, 0xD9]) { return false }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 120,
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options) != nil
    }

    static func download(_ rawURL: String, referer: String? = nil) async throws -> Data {
        guard isLikelyRecipeImageURL(rawURL, sourceURL: referer), let url = URL(string: rawURL) else {
            throw CompanionError.invalidURL(rawURL)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("image/jpeg,image/png,image/heic,image/webp,image/avif,image/*;q=0.8", forHTTPHeaderField: "Accept")
        if let referer, !referer.isEmpty { request.setValue(referer, forHTTPHeaderField: "Referer") }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), isUsable(data) else {
            throw CompanionError.parseFailed("The image URL did not return a usable recipe photo.")
        }
        return data
    }

    static func hydrate(_ recipes: [UserRecipe], maximumConcurrent: Int = 6) async -> [UserRecipe] {
        await withTaskGroup(of: (Int, UserRecipe?).self) { group in
            var iterator = recipes.enumerated().makeIterator()
            var results = Array<UserRecipe?>(repeating: nil, count: recipes.count)

            func submitNext() {
                guard let (index, recipe) = iterator.next() else { return }
                group.addTask {
                    if hasRequiredImage(recipe) { return (index, recipe) }
                    guard let imageURL = recipe.imageURL?.nilIfBlank else { return (index, recipe) }
                    do {
                        var hydrated = recipe
                        hydrated.imageData = try await download(imageURL, referer: recipe.sourceURL)
                        hydrated.imageValidatedAt = Date()
                        return (index, hydrated)
                    } catch {
                        return (index, recipe)
                    }
                }
            }

            for _ in 0..<min(max(1, maximumConcurrent), recipes.count) { submitNext() }
            while let (index, recipe) = await group.next() {
                results[index] = recipe
                submitNext()
            }
            return results.compactMap { $0 }
        }
    }
}
