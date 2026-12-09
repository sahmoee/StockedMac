#!/usr/bin/env python3
"""Fixture-test actual Stocked browse rules without accessing websites or app data."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
HARVEST = ROOT / "StockedMac/Harvest"
types = (HARVEST / "HarvestTypes.swift").read_text()
normalization = types.split("    static func normalized(_ url: URL) -> URL {", 1)[1].split("\n}\n", 1)[0]
unique = types.split("nonisolated extension Array where Element == String {", 1)[1].split("\n}\n", 1)[0]
fixture = """import Foundation
nonisolated struct SourceCategory { let url: String; let name: String; let group: String? }
nonisolated struct DiscoveredLink { let url: String; let title: String? }
""" + ("\nnonisolated enum URLSafety {\n    static func normalized(_ url: URL) -> URL {" + normalization + "\n}\n") + (
    "\nnonisolated extension Array where Element == String {" + unique + "\n}\n"
)
fixture += r"""
let browse = ImporterBrowseEvidence.self
func verify(_ condition: Bool, _ message: String) {
    guard condition else { print("FAIL: \(message)"); exit(1) }
}
func category(_ name: String, _ slug: String, group: String? = nil) -> SourceCategory {
    SourceCategory(url: "https://food.example/" + slug, name: name, group: group)
}

verify(Set(browse.siteCuisines(tags: [" Korean ", "Tex–Mex", "Soul Food"]).map(\.name))
       == Set(["Korean", "Tex-Mex", "Soul Food"]), "canonical publisher tags")
verify(browse.siteCuisines(tags: ["Korean language lessons", "Cookouts", "Super Korean Cuisine"]).isEmpty,
       "arbitrary title fragments and event terms are not site classifications")
let birthdays = category("Birthdays", "birthdays/")
let cookouts = category("Cookouts", "cookouts")
let july = category("Fourth of July", "fourth-of-july")
let korean = category("Korean", "korean")
verify([birthdays, cookouts, july].allSatisfy { browse.collectionKind($0) == .occasions },
       "Birthdays, Cookouts, Fourth of July are occasions")
verify(browse.collectionKind(korean) == .cuisines, "Korean collection classification")
verify(browse.collectionKind(category("Birthday Cakes", "birthday-cakes", group: "Food & dish types")) == .other,
       "a cake collection is not the Birthdays event")
let cake = DiscoveredLink(url: "https://food.example/recipe/Birthday-Cake/", title: "Birthday Cake")
let impostor = DiscoveredLink(url: "https://FOOD.example/birthdays?utm_medium=social#list", title: "Birthdays")
let duplicate = DiscoveredLink(url: "https://food.example/recipe/Birthday-Cake?utm_medium=social", title: "Birthday Cake")
let stew = DiscoveredLink(url: "https://food.example/recipe?id=2", title: "Stew")
let confirmed = [impostor, cake, duplicate, stew]
let hubs = browse.collectionKeys([birthdays, cookouts, july, korean])
let listed = [impostor.url, duplicate.url, "https://food.example/uncorroborated", "https://food.example/recipe?id=1"]
let recipes = browse.recipes(confirmed: confirmed, collectionKeys: hubs, includeURLs: listed)
verify(recipes.map(\.title) == ["Birthday Cake"], "occasion group links never enter recipes; verified cake stays")
verify(browse.recipes(confirmed: confirmed, collectionKeys: hubs).map(\.title) == ["Birthday Cake", "Stew"],
       "general results exclude known hubs and deduplicate tracking/fragment and trailing slash")
verify(browse.key("https://food.example/Cake") != browse.key("https://food.example/cake"), "path case retained")
verify(browse.recipes(confirmed: confirmed, collectionKeys: hubs, includeURLs: []).isEmpty,
       "empty collection membership cannot bring in unrelated or unverified recipes")
print("9 importer taxonomy checks passed")
"""
with tempfile.TemporaryDirectory(prefix="stocked-taxonomy-") as temp:
    main = Path(temp) / "main.swift"
    main.write_text(fixture)
    binary = Path(temp) / "fixture"
    subprocess.run(
        ["xcrun", "swiftc", "-default-isolation", "MainActor",
         str(main), str(HARVEST / "RecipeBrowseTaxonomy.swift"),
         str(HARVEST / "ImporterBrowseEvidence.swift"), "-o", str(binary)],
        check=True,
    )
    subprocess.run([str(binary)], check=True)
