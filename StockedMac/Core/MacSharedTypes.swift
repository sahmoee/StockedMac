import Foundation

nonisolated enum SourceBadge: String, Codable, CaseIterable, Sendable {
    case verified = "Verified"
    case estimated = "Estimated"
    case userAdded = "User added"
    case aiParsed = "AI parsed"
    case needsReview = "Needs review"
}

nonisolated enum DishRole: String, Codable, Sendable, CaseIterable {
    case entree
    case side
    case component
    case fullMeal
    case unspecified

    var label: String {
        switch self {
        case .entree: return "Entrée"
        case .side: return "Side"
        case .component: return "Component"
        case .fullMeal: return "Full meal"
        case .unspecified: return "Recipe"
        }
    }
}

nonisolated extension String {
    var nilIfBlank: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// Named and numeric HTML entities decoded (`&amp;`, `&rsquo;`, `&#8211;`, `&#x2019;`).
    /// `&amp;` goes last so "&amp;#8211;" stays the literal text "&#8211;".
    var htmlEntitiesDecoded: String {
        guard contains("&") else { return self }
        let named = ["&quot;": "\"", "&apos;": "'", "&lt;": "<", "&gt;": ">", "&nbsp;": " ",
                     "&rsquo;": "\u{2019}", "&lsquo;": "\u{2018}", "&rdquo;": "\u{201D}",
                     "&ldquo;": "\u{201C}", "&ndash;": "\u{2013}", "&mdash;": "\u{2014}",
                     "&hellip;": "\u{2026}", "&deg;": "\u{00B0}", "&frac12;": "\u{00BD}",
                     "&frac14;": "\u{00BC}", "&frac34;": "\u{00BE}", "&eacute;": "\u{00E9}"]
        var text = self
        for (entity, value) in named { text = text.replacingOccurrences(of: entity, with: value) }
        if let numeric = try? NSRegularExpression(pattern: "&#([xX][0-9a-fA-F]{1,6}|[0-9]{1,7});") {
            for match in numeric.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                guard let whole = Range(match.range, in: text),
                      let digits = Range(match.range(at: 1), in: text) else { continue }
                let code = text[digits]
                let value = code.hasPrefix("x") || code.hasPrefix("X")
                    ? UInt32(code.dropFirst(), radix: 16) : UInt32(code)
                guard let value, let scalar = Unicode.Scalar(value) else { continue }
                text.replaceSubrange(whole, with: String(Character(scalar)))
            }
        }
        return text.replacingOccurrences(of: "&amp;", with: "&")
    }

    func matches(_ pattern: String, group: Int = 0) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let fullRange = NSRange(startIndex..., in: self)
        return expression.matches(in: self, range: fullRange).compactMap { match in
            guard group < match.numberOfRanges,
                  let range = Range(match.range(at: group), in: self) else { return nil }
            return String(self[range])
        }
    }
}

nonisolated func normalizedTitle(_ title: String) -> String {
    title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        .components(separatedBy: CharacterSet.alphanumerics.inverted)
        .filter { !$0.isEmpty }
        .joined(separator: " ")
}
