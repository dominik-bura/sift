import Darwin
import Foundation

/// Automatically include local Git checkouts at ~/repo or ~/container/repo.
/// Only identified checkouts become scan roots, never the whole home or a
/// mixed container's unrelated files. No Git commands or file contents needed.
struct HomeProjectDiscovery: Sendable {
    var home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    var maximumEntries = 4_096
    var maximumDuration: TimeInterval = 2

    static func isLocalDirectory(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && info.st_flags & UInt32(SF_DATALESS) == 0
    }

    func roots(excluding excluded: [String] = []) -> [URL] {
        let privacy = StoragePrivacyPolicy(home: home.path)
        let deadline = Date().addingTimeInterval(maximumDuration)
        let excluded = excluded.map(StoragePrivacyPolicy.canonical)
        let skip = Set(CleanupKind.supported.map(\.directoryName) + ["Library", "Applications", "Public", "Sites", "vendor"])
        var remaining = maximumEntries
        func allowed(_ url: URL) -> Bool {
            let path = StoragePrivacyPolicy.canonical(url.path)
            guard !privacy.isProtected(path), !skip.contains(url.lastPathComponent),
                  !excluded.contains(where: { path == $0 || path.hasPrefix($0 + "/") }),
                  !["app", "bundle", "framework"].contains(url.pathExtension.lowercased()) else { return false }
            var info = stat()
            return lstat(url.path, &info) == 0 && Self.isLocalDirectory(info)
        }
        func children(_ url: URL) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        }
        func isCheckout(_ url: URL) -> Bool {
            var marker = stat()
            guard lstat(url.appendingPathComponent(".git").path, &marker) == 0 else { return false }
            let type = marker.st_mode & S_IFMT
            return type == S_IFDIR || type == S_IFREG
        }
        var found: [URL] = [], containers: [URL] = []
        // Check all top-level roots first so one large container cannot hide
        // another top-level checkout such as ~/promptic.
        for child in children(home).sorted(by: { $0.path < $1.path }) {
            guard remaining > 0, Date() < deadline else { break }
            remaining -= 1
            guard allowed(child) else { continue }
            if isCheckout(child) { found.append(URL(fileURLWithPath: StoragePrivacyPolicy.canonical(child.path))) }
            else { containers.append(child) }
        }
        for container in containers {
            guard remaining > 0, Date() < deadline else { break }
            for child in children(container) {
                guard remaining > 0, Date() < deadline else { break }
                remaining -= 1
                if allowed(child), isCheckout(child) { found.append(URL(fileURLWithPath: StoragePrivacyPolicy.canonical(child.path))) }
            }
        }
        return found.sorted { $0.path < $1.path }
    }
}
