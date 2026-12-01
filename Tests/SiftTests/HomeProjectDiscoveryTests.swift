import Darwin
import XCTest
@testable import Sift

final class HomeProjectDiscoveryTests: XCTestCase {
    private func fixture() throws -> URL {
        let home = URL(fileURLWithPath: "/private/tmp/Sift-home-projects-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }
    private func directory(_ path: String, home: URL) throws -> URL {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    func testTopLevelAndContainerCheckoutsAreAddedButNotTheContainerOrUnrelatedFiles() throws {
        let home = try fixture(); defer { try? FileManager.default.removeItem(at: home) }
        _ = try directory("promptic/.git", home: home)
        _ = try directory("Intern/customGPT/.git", home: home)
        _ = try directory("Intern/customGPT-oauth-callback/.git", home: home)
        _ = try directory("Intern/Photos", home: home)
        let roots = HomeProjectDiscovery(home: home).roots().map(\.path)
        XCTAssertEqual(Set(roots), Set(["promptic", "Intern/customGPT", "Intern/customGPT-oauth-callback"].map { home.appendingPathComponent($0).path }))
        XCTAssertFalse(roots.contains(home.appendingPathComponent("Intern").path))
    }
    func testProtectedLocationsSymlinksDependenciesAndDeepRepositoriesAreNotSearched() throws {
        let home = try fixture(); defer { try? FileManager.default.removeItem(at: home) }
        for path in ["Documents/private/.git", "Library/private/.git", "Pictures/private/.git", "node_modules/package/.git", "Intern/Music.musiclibrary/.git", "Intern/nested/deep/.git"] {
            _ = try directory(path, home: home)
        }
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("redirect"), withDestinationURL: home.appendingPathComponent("Documents"))
        XCTAssertTrue(HomeProjectDiscovery(home: home).roots().isEmpty)
    }
    func testGitWorktreeMarkerFilesAndExplicitExclusionsAreSupported() throws {
        let home = try fixture(); defer { try? FileManager.default.removeItem(at: home) }
        let checkout = try directory("Intern/customGPT", home: home)
        try Data("gitdir: /fixture/common/worktrees/customGPT\n".utf8).write(to: checkout.appendingPathComponent(".git"))
        XCTAssertEqual(HomeProjectDiscovery(home: home).roots().map(\.path), [checkout.path])
        XCTAssertTrue(HomeProjectDiscovery(home: home).roots(excluding: [checkout.path]).isEmpty)
        XCTAssertTrue(HomeProjectDiscovery(home: home).roots(excluding: [home.appendingPathComponent("Intern").path]).isEmpty)
    }
    @MainActor func testT3WorktreesRemainADefaultRoot() throws {
        let home = try fixture(); defer { try? FileManager.default.removeItem(at: home) }
        let t3 = try directory(".t3/worktrees", home: home)
        XCTAssertTrue(AppModel.defaultSearchRoots(home: home).contains { $0.path == t3.path })
    }
    func testDiscoveryBudgetCanStopWithoutRecursivelyWalkingHome() throws {
        let home = try fixture(); defer { try? FileManager.default.removeItem(at: home) }
        _ = try directory("Intern/customGPT/.git", home: home)
        XCTAssertTrue(HomeProjectDiscovery(home: home, maximumEntries: 0).roots().isEmpty)
    }
    func testCloudPlaceholderFlagIsRecognizedByTheNativeMetadataGuard() {
        var info = stat(); info.st_mode = mode_t(S_IFDIR)
        XCTAssertTrue(HomeProjectDiscovery.isLocalDirectory(info))
        info.st_flags = UInt32(SF_DATALESS)
        XCTAssertFalse(HomeProjectDiscovery.isLocalDirectory(info))
        info.st_flags = 0; info.st_mode = mode_t(S_IFLNK)
        XCTAssertFalse(HomeProjectDiscovery.isLocalDirectory(info))
    }
}
