import Foundation
import XCTest
@testable import Stocked

/// Key removed the Shared Catalogue license / permission gate on 2026-12-16.
/// These tests fail the build if any form of it is reintroduced — a license or
/// permission-reference field, a "I have permission" checkbox, or publishing that
/// refuses a blank reference. Do not delete or weaken this file to get a change in.
@MainActor
final class PublishingNoLicenseGateTests: XCTestCase {

    private static let banned = [
        "license or permission",
        "permission reference",
        "cataloguerightsfields",
        "i have permission",
        "confirm permission",
        "rights reference is required",
        "license reference is required",
    ]

    private var sourceRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()      // PresentationTests
            .deletingLastPathComponent()      // repo root
            .appendingPathComponent("StockedMac", isDirectory: true)
    }

    func testNoLicenseOrPermissionGateInAppSource() throws {
        let files = FileManager.default.enumerator(at: sourceRoot, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" } ?? []
        XCTAssertFalse(files.isEmpty, "Could not find app sources at \(sourceRoot.path)")
        var hits: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let lower = line.lowercased()
                for phrase in Self.banned where lower.contains(phrase) {
                    hits.append("\(file.lastPathComponent):\(index + 1) contains \"\(phrase)\"")
                }
            }
        }
        XCTAssertTrue(hits.isEmpty, "Shared Catalogue license/permission gate was reintroduced:\n" + hits.joined(separator: "\n"))
    }

    func testBlankReferenceStillPublishes() {
        XCTAssertNotNil(HarvestCloudSync.catalogueRightsReference(""))
        XCTAssertNotNil(HarvestCloudSync.catalogueRightsReference("   "))
    }
}
