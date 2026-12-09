#!/usr/bin/env python3
"""Offline contract checks for the Mac importer; no app data, URL loading or credentials."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
model = (ROOT / 'StockedMac/Harvest/HarvestModel.swift').read_text()
transport = (ROOT / 'StockedMac/Harvest/HarvestCloudSync.swift').read_text()
view = (ROOT / 'StockedMac/Views/MacImporterView.swift').read_text()
app = (ROOT / 'StockedMac/StockedMacApp.swift').read_text()

# Check actual Swift logic with synthetic dependencies, then use the full app build to
# check integration with its real types. In particular this stub is not a URLSafety test.
parser = model.split('nonisolated static func importerSiteProfiles', 1)[1].split(
    '    func importSourcesFromFile()', 1)[0]
times = transport.split('        if let prep = times.prepMinutes', 1)[1].split('        return dict', 1)[0]
swift = '''
import Foundation
enum DiscoveryMode { case sitemapOnly, htmlListing }
struct SourceProfile {
    var name: String; var baseURL: String
    var id = "example"; var sitemapURLs = [String]()
    var discoveryMode = DiscoveryMode.sitemapOnly
}
enum URLSafety {
    static func normalized(_ url: URL) -> URL { url }
}
enum Hashing { static func sha256(_ input: String) -> String { "fixture-hash" } }
enum CooklangFederationPolicy {
    static func publicURL(_ raw: String) -> URL? {
        guard let u = URL(string: raw), u.scheme == "https", u.user == nil,
              u.host?.hasSuffix(".example") == true else { return nil }
        return u
    }
}
enum Harness {
    static func parseSourceList(_ host: String) -> [SourceProfile] {
        [.init(name: host, baseURL: "https://" + host)]
    }
    static func importerSiteProfiles''' + parser + '''
}
struct RecipeTimes { var prepMinutes: Int?; var cookMinutes: Int?; var totalMinutes: Int? }
func minutesLabel(_ n: Int) -> String { "\\(n) min" }
func wire(_ times: RecipeTimes) -> [String: String] {
    var dict: [String: String] = [:]
    if let prep = times.prepMinutes''' + times + '''
    return dict
}
precondition(wire(.init(totalMinutes: 40)) == ["totalTime": "40 min"])
precondition(wire(.init(prepMinutes: 10, totalMinutes: 40)) == ["prepTime": "10 min", "totalTime": "40 min"])
precondition(wire(.init(prepMinutes: 10, cookMinutes: 20, totalMinutes: 40)) == ["prepTime": "10 min", "cookTime": "20 min", "totalTime": "40 min"])
precondition(wire(.init()).isEmpty)
let sites = Harness.importerSiteProfiles("""
# comments.example
Lunch | https://food.example/lunch
plain.example
Supper, https://food.example/supper
bad.example | https://127.0.0.1/
bad.example | file:///private
https://person@food.example/no
https://food.example/no?token=fixture
https://food.example/sitemap.xml
""")
precondition(sites.map(\\.baseURL) == ["https://food.example/lunch", "https://plain.example", "https://food.example/supper", "https://food.example/sitemap.xml"])
precondition(sites.first?.name == "Lunch" && sites[2].name == "Supper")
precondition(sites.first?.discoveryMode == .htmlListing && sites[1].discoveryMode == .sitemapOnly)
precondition(sites.last?.sitemapURLs == ["https://food.example/sitemap.xml"])
precondition(Harness.importerSiteProfiles("").isEmpty)
print("9 importer site and duration fixtures passed")
'''
assert 'MacImporterView()' in app and 'start(importerWorkspace: true)' in app
assert 'queueResults: false' in view and 'let queueResults = rotationAddsToQueue' in model
assert 'try saveImporterShares(records)' in model and 'options: .atomic' in model
assert 'rightsConfirmed' in model and 'approval.rightsReference' in model
assert 'kSecAttrSynchronizable as String: false' in transport
assert 'completionHandler(nil)' in transport and '"harvest/managed-approved-cache"' in transport
assert 'recipe.removeValue(forKey: "image")' in transport
assert 'receipt["stored"] as? Int == 1' in transport and 'receipt["photoDigest"] as? String == digest' in transport
assert 'importerBatchApproval = verifiedRights.map { (selected, batch.host, $0) }' in model
assert 'saveImporterReview(draft.id, reason: reason)' in model and 'persistImporterLinkFailures()' in model
assert 'Button("Import Recipes"' in view and "harvest.importForReviewBatch()" in view
assert "batchApprovalSheet" not in view and 'Link("View Original Recipe"' in view
assert "startImporterBatch(verifiedRights: nil)" in model
assert 'guard let image = recipe["imageURL"] as? String' in transport
assert 'approval.urls.contains(outcome.url)' in model and '!detail.wasUpdate' in model
assert 'importSettings.useWorkerFallback = false' in model
with tempfile.TemporaryDirectory(prefix='stocked-importer-contract.') as folder:
    path = Path(folder) / 'main.swift'
    path.write_text(swift)
    subprocess.run(['xcrun', 'swift', str(path)], check=True)
print('Importer source integration and no-network publishing invariants passed')
