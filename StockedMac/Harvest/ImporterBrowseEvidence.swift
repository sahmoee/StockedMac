import Foundation

/// Browse labels and publication eligibility are intentionally separate. A site
/// can claim a cuisine in its profile, and a collection can group confirmed
/// recipes, but neither is itself evidence that an individual page is a recipe.
nonisolated enum ImporterBrowseEvidence {
    static let cuisineGroup = "Cuisines & cultures"
    static let occasionGroup = "Occasions & events"

    enum CollectionKind: String, CaseIterable {
        case cuisines = "Cuisines"
        case occasions = "Occasions"
        case other = "Other Collections"
    }

    static func siteCuisines(tags: [String]) -> [RecipeBrowseCategory] {
        let evidence = Set(tags.map(normalizedTag))
        return RecipeBrowseTaxonomy.categories(in: cuisineGroup)
            .filter { $0.terms.contains(where: evidence.contains) }
    }

    static func collectionKind(_ category: SourceCategory) -> CollectionKind {
        // Keep the detected browse group when it is specific. Otherwise, use
        // exact category aliases to recover labels without guessing from a host.
        switch category.group {
        case cuisineGroup: return .cuisines
        case occasionGroup: return .occasions
        default:
            let label = normalizedTag(category.name)
            if RecipeBrowseTaxonomy.categories(in: occasionGroup).contains(where: { $0.terms.contains(label) }) {
                return .occasions
            }
            if !siteCuisines(tags: [category.name]).isEmpty {
                return .cuisines
            }
            return .other
        }
    }

    static func collectionKeys(_ categories: [SourceCategory]) -> Set<String> {
        Set(categories.map { key($0.url) })
    }

    static func recipes(
        confirmed: [DiscoveredLink],
        collectionKeys: Set<String>,
        includeURLs: [String]? = nil
    ) -> [DiscoveredLink] {
        let allowed = includeURLs.map { Set($0.map(key)) }
        var seen = Set<String>()
        return confirmed.filter { recipe in
            let identity = key(recipe.url)
            return !collectionKeys.contains(identity)
                && (allowed?.contains(identity) ?? true)
                && seen.insert(identity).inserted
        }
    }

    static func key(_ raw: String) -> String {
        guard let url = URL(string: raw),
              var components = URLComponents(url: URLSafety.normalized(url), resolvingAgainstBaseURL: false)
        else { return raw }
        // Treat a trailing collection slash as equivalent; retain meaningful
        // query parameters and case-sensitive path segments.
        while components.percentEncodedPath.hasSuffix("/") {
            components.percentEncodedPath.removeLast()
        }
        return components.string ?? raw
    }

    private static func normalizedTag(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }
}
