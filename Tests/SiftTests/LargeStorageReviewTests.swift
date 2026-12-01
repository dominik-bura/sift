import AppKit
import Darwin
import SwiftUI
import XCTest
@testable import Sift

private struct ReviewFixture {
    let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("Sift-review-tests-\(UUID())")
    var home: URL { root.appendingPathComponent("home") }
    var projects: URL { home.appendingPathComponent("Documents/Projects") }
    func folder(_ path: String) throws -> URL {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    func file(_ path: String, size: Int = 8192) throws -> URL {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 71, count: size).write(to: url)
        return url
    }
    var service: LargeStorageReviewService { .init(home: home, applicationRoots: [], threshold: 1, maximumDuration: 10) }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

final class LargeStorageReviewTests: XCTestCase {
    func testReadOnlyReviewWhenExplicitlyRequested() throws {
        guard let output = ProcessInfo.processInfo.environment["SIFT_REVIEW_REPORT"] else { throw XCTSkip("Opt-in read-only review") }
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let stored = UserDefaults(suiteName: "com.dominikbura.sift.dev")?.stringArray(forKey: "searchRoots") ?? []
        let added = UserDefaults(suiteName: "com.dominikbura.sift.dev")?.stringArray(forKey: "largeStorageReviewFolders.v1") ?? []
        let roots = stored.map { URL(fileURLWithPath: $0) } + [home.appendingPathComponent("Documents/Eigene_Projekte"), home.appendingPathComponent("conductor/workspaces"), home.appendingPathComponent(".codex/worktrees")]
        let report = LargeStorageReviewService().scan(projectRoots: roots, customRoots: added.map { URL(fileURLWithPath: $0) }, cancellation: CommandCancellation())
        let rows: [[String: Any]] = report.items.map { ["name": $0.location.name, "path": $0.location.url.path, "bytes": $0.bytes, "partial": $0.isPartial, "warnings": $0.warnings] }
        let result: [String: Any] = ["checked": report.checked, "discovered": report.discovered, "limited": report.limited, "items": rows]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: output), options: .atomic)
    }
    func testAlfredInstalledDataAndSDKInsideConfiguredProjectAreDiscoveredWithoutScanningHome() throws {
        let f = ReviewFixture(); defer { f.remove() }
        _ = try f.file("Library/Application Support/Alfred/services/home-assistant/haos.qcow2")
        let sdk = try f.folder("Documents/Projects/pilot/.tools/esp-idf")
        _ = try f.file("Documents/Projects/pilot/.tools/esp-idf/toolchain")
        _ = try f.file("Documents/Unconfigured/esp-idf/ignored")
        let locations = f.service.locations(projectRoots: [f.projects], customRoots: [])
        XCTAssertTrue(locations.contains { $0.name == "Alfred installed data" && $0.kind == .installedData })
        XCTAssertTrue(locations.contains { $0.url.path == sdk.path && $0.kind == .toolchain })
        XCTAssertFalse(locations.contains { $0.url.path.contains("Unconfigured") })
        let report = f.service.scan(projectRoots: [f.projects], customRoots: [], cancellation: CommandCancellation())
        XCTAssertEqual(report.items.count, 2)
        XCTAssertTrue(report.items.allSatisfy { $0.bytes > 0 && !$0.isPartial })
    }

    func testDiscoverySkipsDependenciesAndRecognizesVMDisks() throws {
        let f = ReviewFixture(); defer { f.remove() }
        let disk = try f.file("Documents/Projects/pilot/haos.qcow2")
        _ = try f.file("Documents/Projects/pilot/node_modules/package/esp-idf/ignored")
        let locations = f.service.locations(projectRoots: [f.projects], customRoots: [])
        XCTAssertEqual(locations.map(\.url), [disk])
        XCTAssertEqual(locations.first?.kind, .virtualMachine)
    }

    func testVersionedEspressifSDKsAreDiscoveredInsidePilotWorkspaces() throws {
        let f = ReviewFixture(); defer { f.remove() }
        let sdk = try f.folder("Documents/Projects/pilot/.runtime/esp-idf-5.4.4")
        _ = try f.file("Documents/Projects/pilot/.runtime/esp-idf-5.4.4/compiler")
        XCTAssertTrue(f.service.locations(projectRoots: [f.projects], customRoots: []).contains { $0.url.path == sdk.path && $0.kind == .toolchain })
    }

    func testMediaLibrariesAndSymlinkTargetsAreExcludedAndReportedWithoutFollowingThem() throws {
        let f = ReviewFixture(); defer { f.remove() }
        let root = try f.folder("Documents/Projects/pilot")
        _ = try f.file("Documents/Projects/pilot/keep", size: 8192)
        _ = try f.file("Documents/Projects/pilot/Personal.musiclibrary/private", size: 1_000_000)
        let outside = try f.folder("Library/Mail")
        _ = try f.file("Library/Mail/private", size: 1_000_000)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("redirect"), withDestinationURL: outside)
        let report = f.service.scan(projectRoots: [], customRoots: [root], cancellation: CommandCancellation())
        let item = try XCTUnwrap(report.items.first)
        XCTAssertLessThan(item.bytes, 100_000)
        XCTAssertTrue(item.isPartial)
        XCTAssertTrue(item.warnings.contains { $0.contains("Personal.musiclibrary") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.appendingPathComponent("private").path))
    }

    func testRedirectedKnownLocationIsNotEvenDiscovered() throws {
        let f = ReviewFixture(); defer { f.remove() }
        let outside = try f.folder("Library/Mail")
        _ = try f.folder(".ollama")
        try FileManager.default.createSymbolicLink(at: f.home.appendingPathComponent(".ollama/models"), withDestinationURL: outside)
        XCTAssertTrue(f.service.locations(projectRoots: [], customRoots: []).isEmpty)
        XCTAssertFalse(f.service.acceptsCustomRoot(f.home.appendingPathComponent(".ollama/models")))
    }

    func testSparseVMReportsAllocatedBytesNotItsLogicalCapacity() throws {
        let f = ReviewFixture(); defer { f.remove() }
        let disk = try f.file("Documents/Projects/pilot/haos.qcow2")
        let handle = try FileHandle(forWritingTo: disk)
        try handle.truncate(atOffset: 5_000_000_000); try handle.close()
        let report = f.service.scan(projectRoots: [f.projects], customRoots: [], cancellation: CommandCancellation())
        let item = try XCTUnwrap(report.items.first)
        XCTAssertLessThan(item.bytes, 1_000_000)
        XCTAssertGreaterThan(item.bytes, 0)
        XCTAssertFalse(item.isPartial)
    }

    func testHardLinkedFilesAreNotCountedTwiceWithinLocationAndContentsStayUntouched() throws {
        let f = ReviewFixture(); defer { f.remove() }
        let root = try f.folder(".ollama/models")
        let original = try f.file(".ollama/models/model", size: 65_536)
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.linkItem(at: original, to: alias)
        let before = try Data(contentsOf: original)
        let item = try XCTUnwrap(f.service.scan(projectRoots: [], customRoots: [], cancellation: CommandCancellation()).items.first)
        XCTAssertLessThan(item.bytes, 100_000)
        XCTAssertEqual(try Data(contentsOf: original), before)
        XCTAssertEqual(try Data(contentsOf: alias), before)
    }

    func testOverlappingReviewLocationsAreDeduplicatedAndBroadRootsAreRejected() throws {
        let f = ReviewFixture(); defer { f.remove() }
        let parent = try f.folder("Documents/Projects/pilot")
        _ = try f.file("Documents/Projects/pilot/esp-idf/compiler")
        let locations = f.service.locations(projectRoots: [f.projects], customRoots: [parent, parent])
        XCTAssertEqual(locations.count, 1)
        XCTAssertEqual(locations.first?.url.path, parent.path)
        XCTAssertTrue(locations.first?.alwaysShow == true)
        for root in [URL(fileURLWithPath: "/"), f.home, f.home.appendingPathComponent("Documents"), URL(fileURLWithPath: "/Volumes")] {
            XCTAssertFalse(f.service.acceptsCustomRoot(root))
        }
    }

    func testBudgetExhaustionIsPartialNotAnEmptyOrCompleteMeasurement() throws {
        let f = ReviewFixture(); defer { f.remove() }
        _ = try f.file(".ollama/models/a")
        _ = try f.file(".ollama/models/b")
        var service = f.service; service.maximumEntries = 1
        let report = service.scan(projectRoots: [], customRoots: [], cancellation: CommandCancellation())
        XCTAssertTrue(report.limited)
        let item = try XCTUnwrap(report.items.first)
        XCTAssertTrue(item.isPartial)
        XCTAssertTrue(item.sizeLabel == "Size unavailable" || item.sizeLabel.hasPrefix("≥ "))
        let cancellation = CommandCancellation(); cancellation.cancel()
        let stopped = service.scan(projectRoots: [], customRoots: [], cancellation: cancellation)
        XCTAssertTrue(stopped.limited)
        XCTAssertEqual(stopped.checked, 0)
    }

    func testDefaultsRespectThresholdButExplicitFoldersRemainVisible() throws {
        let f = ReviewFixture(); defer { f.remove() }
        _ = try f.file(".ollama/models/small")
        var service = f.service; service.threshold = 1_000_000_000
        XCTAssertTrue(service.scan(projectRoots: [], customRoots: [], cancellation: CommandCancellation()).items.isEmpty)
        let report = service.scan(projectRoots: [], customRoots: [f.home.appendingPathComponent(".ollama/models")], cancellation: CommandCancellation())
        XCTAssertEqual(report.items.count, 1)
        XCTAssertTrue(report.items.first?.location.alwaysShow == true)
    }

    @MainActor func testModelKeepsReviewSeparateFromCleanupAndViewFitsBothAppearances() async throws {
        let f = ReviewFixture(); defer { f.remove() }
        _ = try f.file(".ollama/models/model")
        let suite = "Sift-review-model-test-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = LargeStorageReviewModel(service: f.service, preferences: preferences)
        model.refresh(projectRoots: [])
        for _ in 0..<200 {
            if !model.isScanning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isScanning)
        XCTAssertEqual(model.items.count, 1)
        XCTAssertEqual(model.checked, model.discovered)
        let inventory = CleanupInventory(worktreeBytes: 123, caches: [], docker: .unavailable("Fixture"))
        XCTAssertEqual(inventory.storedBytes, 123, "Review data is never added to cleanup inventory")
        for scheme in [ColorScheme.light, .dark] {
            let host = NSHostingView(rootView: LargeStorageReviewView(model: model, projectRoots: []).frame(width: 424).environment(\.colorScheme, scheme))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 424)
            XCTAssertLessThan(host.fittingSize.height, 500)
        }
    }
}
