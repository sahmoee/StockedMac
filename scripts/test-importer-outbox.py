#!/usr/bin/env python3
"""Exercise the exact Mac approval/retry methods with synthetic data and a fake publisher."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
model = (ROOT / 'StockedMac/Harvest/HarvestModel.swift').read_text()
methods = model.split('    private func loadImporterShares()', 1)[1].split(
    '    /// Pushes every approved', 1)[0]
photo_policy = (ROOT / 'StockedMac/Core/MacRecipeImagePolicy.swift').read_text().split(
    'nonisolated enum MacRecipeImagePolicy {', 1)[1].split('    static func isPublicImport(', 1)[0]
value_type = model.split('    struct ImporterShare: Codable', 1)[1].split(
    '    private var importerSharesURL:', 1)[0]
batch = model.split('    private func nextImporterSiteBatch()', 1)[1].split(
    '    func importURLs(skipVerify:', 1)[0]
swift = r'''
import CryptoKit
import Foundation

struct Source: Codable { let url: String; let canonicalURL: String? }
struct Image: Codable { let originalURL: String; let localPath: String?; var hasLocalFile: Bool { localPath != nil } }
struct RecipeDraft: Codable {
    let id: UUID
    var title: String
    let source: Source
    var image: Image?
    var exportProblems: [String] { title.isEmpty ? ["missing title"] : [] }
}
enum CooklangFederationPolicy {
    static func publicURL(_ text: String) -> URL? {
        guard let url = URL(string: text), url.scheme == "https", url.host?.hasSuffix(".example") == true,
              url.user == nil else { return nil }
        return url
    }
}
enum Hashing {
    static func sha256(_ value: String) -> String { SHA256.hash(data: Data(value.utf8)).description }
}
enum MacRecipeImagePolicy {''' + photo_policy + r'''
    static func isVerifiedCatalogueImage(_ data: Data) -> Bool { data.first == 1 || data.first == 2 }
}
enum MacServiceError: Error {
    case invalidRequest(String)
}
enum HarvestCloudSync {
    @MainActor static func configuredImporterPublisher() -> Harness.ImporterPublisher? { nil }
}

@MainActor final class Harness {
    typealias ImporterPublisher = @MainActor (RecipeDraft, String, Data) async throws -> Void
    var importerShares: [UUID: ImporterShare] = [:]
    var importerSharesLoaded = false
    var importerPublisher: ImporterPublisher?
    var isCloudSyncing = false
    var cloudSyncStatus: String?
    var recipes: [RecipeDraft] = []
    let importerSharesURL: URL
    let isImporterWorkspace = true
    var isAutopilotRunning = false
    var isImporting = false
    var isBulkVerifying = false
    var importerBatchApproval: (urls: Set<String>, host: String, rights: String)?
    var errorMessage: String?
    var importText = ""
    var queue = [String]()
    var importStarts = 0
    struct Coverage {
        func prioritized<T>(_ values: [T], evidence: (T) -> [String]) -> [T] { values }
    }
    let coveragePlan = Coverage()
    let settings = (importBatchSize: 2, placeholder: false)
    func parsedImportURLs() -> [String] { queue }
    func beginImport(_ urls: [String]) { precondition(!urls.isEmpty); importStarts += 1 }
    func persistImportQueue() {}
    private func nextImporterSiteBatch()''' + batch + r'''
    init(_ url: URL, _ recipes: [RecipeDraft]) {
        importerSharesURL = url
        self.recipes = recipes
    }
    func load() throws { try loadImporterShares() }
    func waitForRetry() async {
        while isCloudSyncing { await Task.yield() }
    }
    struct ImporterShare: Codable''' + value_type + '''
    private func loadImporterShares()''' + methods + r'''
}

@main struct Check {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let file = root.appendingPathComponent("outbox.json")
        let image = root.appendingPathComponent("image-fixture")
        try Data(repeating: 1, count: 5_000).write(to: image)
        let recipe = RecipeDraft(id: UUID(), title: "Synthetic lunch",
                                 source: .init(url: "https://kitchen.example/lunch", canonicalURL: nil),
                                 image: .init(originalURL: "https://kitchen.example/image.jpg", localPath: image.path))
        let rights = "https://kitchen.example/permission"
        let first = Harness(file, [recipe])
        first.approveImporterShare(recipe, rightsReference: rights, rightsConfirmed: false)
        precondition(!FileManager.default.fileExists(atPath: file.path))
        first.approveImporterShare(recipe, rightsReference: rights, rightsConfirmed: true)
        precondition(first.importerShares[recipe.id]?.sharedAt == nil)
        precondition(first.cloudSyncStatus?.contains("not configured") == true)

        let second = Harness(file, [recipe])
        try second.load()
        precondition(second.importerShares[recipe.id]?.rightsReference == rights)
        var attempts = 0
        second.importerPublisher = { draft, reference, photo in
            precondition(!photo.isEmpty)
            precondition(draft.id == recipe.id && reference == rights)
            attempts += 1
            throw URLError(.cannotConnectToHost)
        }
        second.retryImporterShares()
        await second.waitForRetry()
        precondition(attempts == 1 && second.importerShares[recipe.id]?.sharedAt == nil)

        try Data(repeating: 2, count: 5_000).write(to: image)
        second.retryImporterShares()
        await second.waitForRetry()
        precondition(attempts == 1 && second.importerShares[recipe.id]?.reviewReason?.contains("changed") == true)

        second.importerPublisher = { draft, reference, photo in
            precondition(!photo.isEmpty)
            attempts += 1
            precondition(draft.id == recipe.id && reference == rights)
        }
        second.approveImporterShare(recipe, rightsReference: rights, rightsConfirmed: true)
        await second.waitForRetry()
        precondition(attempts == 2 && second.importerShares[recipe.id]?.sharedAt != nil)

        let third = Harness(file, [recipe])
        try third.load()
        precondition(third.importerShares[recipe.id]?.sharedAt != nil)
        third.importerPublisher = { _, _, _ in preconditionFailure("Published twice") }
        third.retryImporterShares()
        await third.waitForRetry()

        let cancel = Harness(root.appendingPathComponent("cancel-fixture.json"), [recipe])
        cancel.approveImporterShare(recipe, rightsReference: rights, rightsConfirmed: true)
        cancel.cancelImporterShare(recipe.id)
        let reopened = Harness(cancel.importerSharesURL, [recipe])
        try reopened.load()
        precondition(reopened.importerShares[recipe.id]?.reviewReason?.contains("canceled") == true)
        let passwordLink = RecipeDraft(id: UUID(), title: "Private", source: .init(url: "https://kitchen.example/private?token=example", canonicalURL: nil), image: recipe.image)
        third.approveImporterShare(passwordLink, rightsReference: rights, rightsConfirmed: true)
        precondition(third.importerShares[passwordLink.id] == nil)
        print("8 Mac outbox cases passed: consent, fail-closed, restart, retry, changed image, receipt, cancellation, private link")

        third.queue = ["https://kitchen.example/one", "https://elsewhere.example/two"]
        precondition(third.importerShareBatchHost == "kitchen.example")
        precondition(third.importAndShareBatch(rightsReference: rights, rightsConfirmed: true))
        precondition(third.importerBatchApproval?.urls == Set(third.queue.prefix(1)))
        precondition(third.importText == third.queue[1])
        third.queue = ["https://kitchen.example/one?filter=private"]
        precondition(third.importerShareBatchHost == nil)
        third.queue = ["https://kitchen.example/one", "https://kitchen.example/two", "https://elsewhere.example/later"]
        precondition(third.importerShareBatchHost == "kitchen.example")
        precondition(!third.importAndShareBatch(rightsReference: "", rightsConfirmed: true))
        precondition(!third.importAndShareBatch(rightsReference: rights, rightsConfirmed: false))
        precondition(third.importAndShareBatch(rightsReference: rights, rightsConfirmed: true))
        precondition(third.importStarts == 2)
        precondition(third.importerBatchApproval?.urls == Set(third.queue.prefix(2)))
        let approvalCount = third.importerShares.count
        precondition(third.importForReviewBatch())
        precondition(third.importerBatchApproval == nil)
        precondition(third.importerShares.count == approvalCount)
        precondition(third.importText == third.queue[2])
        third.isImporting = true
        precondition(!third.importForReviewBatch())
        print("7 batch cases passed; local import never sets a publish approval and won't interrupt a running batch")

        let withoutPhoto = RecipeDraft(id: UUID(), title: "Text only", source: recipe.source, image: nil)
        let badPhoto = RecipeDraft(id: UUID(), title: "Unsafe image", source: recipe.source,
            image: .init(originalURL: "file:///pictures", localPath: image.path))
        let marketingCard = RecipeDraft(id: UUID(), title: "Not a dish photo", source: recipe.source,
            image: .init(originalURL: "https://kitchen.example/default-og.jpg", localPath: image.path))
        let textOnly = Harness(root.appendingPathComponent("text-only-fixture.json"), [withoutPhoto, badPhoto, marketingCard])
        textOnly.approveImporterShare(withoutPhoto, rightsReference: rights, rightsConfirmed: true)
        textOnly.approveImporterShare(badPhoto, rightsReference: rights, rightsConfirmed: true)
        textOnly.approveImporterShare(marketingCard, rightsReference: rights, rightsConfirmed: true)
        precondition(textOnly.importerShares[marketingCard.id] == nil)
        precondition(textOnly.importerShares[withoutPhoto.id] == nil)
        precondition(textOnly.importerShares[badPhoto.id] == nil)
        textOnly.importerPublisher = { _, _, _ in preconditionFailure("Photo gate was bypassed") }
        textOnly.retryImporterShares()
        await textOnly.waitForRetry()
        print("3 photo cases passed: missing, unsafe and placeholder images cannot be published")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='stocked-importer-outbox.') as folder:
    path = Path(folder) / 'Test.swift'
    executable = Path(folder) / 'outbox-test'
    path.write_text(swift)
    subprocess.run(['xcrun', 'swiftc', '-parse-as-library', str(path), '-o', str(executable)], check=True)
    subprocess.run([str(executable), folder], check=True)
