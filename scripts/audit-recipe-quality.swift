// Read-only audit of saved Stocked Mac imports against the app's own standards checklist
// (RecipeDraft.standards in StockedMac/Harvest/HarvestTypes.swift). The same checklist gates
// sharing in the app, so past, current and future imports are judged by one set of rules:
// a title that reads like a recipe, 2+ ingredients, amounts on most ingredients, a method,
// no leftover HTML, a usable photo on disk and a source link.
//
// Run through the wrapper, which compiles this file with the production types:
//   scripts/audit-recipes.sh                  audit this Mac's saved imports
//   scripts/audit-recipes.sh FILE.json        audit another harvest-recipes.json
//   scripts/audit-recipes.sh --urls fix.txt   also write failing recipes' links, one per line,
//                                             to paste into Queue and import again
//   scripts/audit-recipes.sh --all            list every failing recipe (default: first 40)
//   scripts/audit-recipes.sh --self-test      check the text rules only
// Exit status: 0 all pass, 1 some need fixes, 2 the file could not be read.
import Foundation
import ImageIO

// Stand-ins for the two app symbols HarvestTypes.swift uses, with the app's logic.
nonisolated extension String {
    var nilIfBlank: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

nonisolated enum ImageStore {
    static func isUsableImageFile(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url), data.count > 4096,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else { return false }
        return min(width, height) >= 120
    }
}

@main
struct AuditRecipeQuality {
    static func main() {
        var args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--self-test") {
            selfTest()
            print("Self-test passed.")
            return
        }
        let listAll = args.contains("--all")
        args.removeAll { $0 == "--all" }
        var urlsFile: String?
        if let index = args.firstIndex(of: "--urls") {
            guard index + 1 < args.count else { fail("--urls needs a file name") }
            urlsFile = args[index + 1]
            args.removeSubrange(index...index + 1)
        }
        let path = args.first ?? defaultPath()
        let drafts: [RecipeDraft]
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            drafts = try decoder.decode([RecipeDraft].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        } catch {
            fail("Could not read \(path): \(error.localizedDescription)")
        }

        var failing: [(draft: RecipeDraft, checks: [StandardsCheck])] = []
        var required: [String: Int] = [:]
        var recommended: [String: Int] = [:]
        for draft in drafts {
            let report = draft.standards
            for check in report.checks where !check.passed {
                if check.required { required[check.label, default: 0] += 1 } else { recommended[check.label, default: 0] += 1 }
            }
            if !report.requiredPassed { failing.append((draft, report.failedRequired)) }
        }
        let duplicatePages = Dictionary(grouping: drafts, by: \.sourceFingerprint).values.filter { $0.count > 1 }.count
        let duplicateTitles = Dictionary(grouping: drafts) { RecipeTitlePolicy.sortKey($0.title) }.values.filter { $0.count > 1 }

        print("Stocked recipe audit · \(drafts.count) recipes · \(path)")
        print("  Pass: \(drafts.count - failing.count)   Need fixes: \(failing.count)\n")
        printCounts("Required checks failing (these block sharing):", required)
        printCounts("Recommended checks missing (not blocking):", recommended)
        print("Duplicates: \(duplicatePages) source pages imported more than once, \(duplicateTitles.count) repeated titles")
        for group in duplicateTitles.prefix(listAll ? .max : 10) {
            print("  • \(group[0].title) ×\(group.count)")
        }
        if !failing.isEmpty {
            print("\nRecipes needing fixes" + (listAll || failing.count <= 40 ? ":" : " (first 40; --all for every one):"))
            for item in failing.prefix(listAll ? .max : 40) {
                print("  • \(item.draft.title)")
                for check in item.checks {
                    print("      \([check.label, check.detail].compactMap { $0 }.joined(separator: ": "))")
                }
                print("      \(item.draft.source.canonicalURL ?? item.draft.source.url)")
            }
        }
        if let urlsFile {
            var seen = Set<String>()
            let links = failing.map { $0.draft.source.canonicalURL ?? $0.draft.source.url }.filter { seen.insert($0).inserted }
            do {
                try (links.joined(separator: "\n") + "\n").write(toFile: urlsFile, atomically: true, encoding: .utf8)
                print("\nWrote \(links.count) links to \(urlsFile). Paste them into Queue to import again.")
            } catch {
                fail("Could not write \(urlsFile): \(error.localizedDescription)")
            }
        }
        exit(failing.isEmpty ? 0 : 1)
    }

    /// The installed (sandboxed) app first, then an unsandboxed development build.
    static func defaultPath() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let container = home + "/Library/Containers/com.sowens.StockedMac/Data/Library/Application Support/com.sowens.StockedMac/harvest-recipes.json"
        let plain = home + "/Library/Application Support/com.sowens.StockedMac/harvest-recipes.json"
        return FileManager.default.fileExists(atPath: container) ? container : plain
    }

    static func printCounts(_ heading: String, _ counts: [String: Int]) {
        print(heading)
        if counts.isEmpty { print("  none") }
        for (label, count) in counts.sorted(by: { $0.value > $1.value }) {
            print("  \(label.padding(toLength: 30, withPad: " ", startingAt: 0)) \(count)")
        }
        print("")
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(2)
    }

    static func selfTest() {
        func check(_ condition: Bool, _ message: String) { if !condition { fail("Self-test failed: " + message) } }
        check(RecipeText.plain("Mac &amp; Cheese") == "Mac & Cheese", "named entity")
        check(RecipeText.plain("You don&#39;t <b>stir</b>  it") == "You don't stir it", "numeric entity and tag")
        check(RecipeText.plain("Tom&amp;#39;s") == "Tom's", "double-escaped entity")
        check(RecipeText.plain("1&#x2F;2 cup") == "1/2 cup", "hex entity")
        check(RecipeText.plain("Cook for &lt;5 min") == "Cook for <5 min", "escaped less-than survives")
        check(RecipeText.hasMarkup("Creamy &amp; Cheesy") && !RecipeText.hasMarkup("Mac & Cheese"), "markup detection")
        check(RecipeText.titleProblem("First-rolls") != nil, "slug title")
        check(RecipeText.titleProblem("Best Chili | Allrecipes") != nil, "site name in title")
        check(RecipeText.titleProblem("Recipe") != nil, "generic title")
        check(RecipeText.titleProblem("Jell-O Shots") == nil && RecipeText.titleProblem("Chicken Tacos") == nil, "good titles")
        check(["½ cup sugar", "2 eggs", "a bunch of cilantro"].allSatisfy(RecipeText.startsWithAmount), "amounts")
        check(!RecipeText.startsWithAmount("flour"), "no amount")
        check(["salt to taste", "Salt and pepper", "For the topping:", "water"].allSatisfy(RecipeText.needsNoAmount), "lines that need no amount")
        check(!RecipeText.needsNoAmount("chicken thighs"), "ingredient needs an amount")

        func draft(_ ingredients: [String], title: String = "Chicken Tacos") -> RecipeDraft {
            RecipeDraft(title: title,
                        source: HarvestSource(url: "https://example.org/tacos", canonicalURL: nil, host: "example.org", author: nil, attribution: "Example"),
                        ingredientSections: [IngredientSection(name: nil, items: ingredients.map {
                            IngredientItem(raw: $0, quantity: nil, quantityText: nil, unit: nil, name: nil, preparation: nil, notes: nil)
                        })],
                        instructionSections: [InstructionSection(name: nil, steps: ["Cook."])],
                        parser: "self-test", sourceFingerprint: "self-test")
        }
        func failed(_ recipe: RecipeDraft) -> Set<String> { Set(recipe.standards.failedRequired.map(\.label)) }
        check(!failed(draft(["2 cups flour", "1 cup water", "salt"])).contains("Ingredient amounts listed"), "measured recipe passes")
        check(failed(draft(["flour", "sugar", "eggs"])).contains("Ingredient amounts listed"), "unmeasured recipe fails")
        check(failed(draft(["1 egg"])).contains("Has ingredients"), "one ingredient fails")
        check(failed(draft(["2 eggs", "1 tbsp butter"], title: "Eggs &amp; Butter")).contains("No leftover web code"), "HTML fails")
        check(failed(draft(["2 eggs", "1 tbsp butter"])).contains("Image saved to disk"), "missing photo fails")
    }
}
