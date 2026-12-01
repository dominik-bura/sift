import AppKit
import Darwin
import Foundation

/// A separate, read-only inventory. These locations are not cleanup candidates
/// and their attributed allocation must never be added to cleanup totals.
struct LargeStorageLocation: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable {
        case virtualMachine = "Virtual machine", installedData = "Installed app data"
        case toolchain = "SDK / toolchain", models = "AI models", conversations = "Agent conversations"
        case application = "Installed app", archives = "Build archives", custom = "Added folder"
        var symbol: String {
            switch self {
            case .virtualMachine: "desktopcomputer"
            case .installedData, .application: "app"
            case .toolchain: "wrench.and.screwdriver"
            case .models: "brain"
            case .conversations: "text.bubble"
            case .archives: "archivebox"
            case .custom: "folder"
            }
        }
    }
    var id: String { url.path }
    let url: URL
    let name: String
    let kind: Kind
    var alwaysShow = false
}

struct LargeStorageItem: Identifiable, Equatable, Sendable {
    var id: String { location.id }
    let location: LargeStorageLocation
    let bytes: Int64
    let date: Date
    let warnings: [String]
    var isPartial: Bool { !warnings.isEmpty }
    var sizeLabel: String {
        if bytes == 0, isPartial { return "Size unavailable" }
        return (isPartial ? "≥ " : "") + ByteFormatting.string(bytes)
    }
}

struct LargeStorageReviewService: Sendable {
    var home = URL(fileURLWithPath: NSHomeDirectory())
    var applicationRoots = [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Applications")]
    var threshold: Int64 = 1_000_000_000
    var maximumEntries = 1_000_000
    var maximumDuration: TimeInterval = 45
    var perLocationDuration: TimeInterval = 10
    var discoveryDirectoryLimit = 3_000
    static let mediaPackages = Set(["photoslibrary", "photolibrary", "musiclibrary", "aplibrary"])
    private var fileManager: FileManager { .default }

    struct Report: Sendable {
        let items: [LargeStorageItem]
        let checked: Int
        let discovered: Int
        let limited: Bool
        let discoveryLimited: Bool
        let date: Date
    }

    func locations(projectRoots: [URL], customRoots: [URL]) -> [LargeStorageLocation] {
        discoverLocations(projectRoots: projectRoots, customRoots: customRoots).locations
    }
    private func discoverLocations(projectRoots: [URL], customRoots: [URL]) -> (locations: [LargeStorageLocation], limited: Bool) {
        var locations: [LargeStorageLocation] = []
        let definitions: [(String, String, LargeStorageLocation.Kind)] = [
            ("Library/Application Support/Alfred", "Alfred installed data", .installedData),
            (".lima", "Lima virtual machines", .virtualMachine),
            (".colima", "Colima virtual machines", .virtualMachine),
            (".orbstack/data", "OrbStack data", .virtualMachine),
            (".espressif", "Espressif toolchains", .toolchain),
            ("esp/esp-idf", "ESP-IDF", .toolchain),
            ("Library/Android/sdk", "Android SDK", .toolchain),
            (".ollama/models", "Ollama models", .models),
            (".lmstudio/models", "LM Studio models", .models),
            (".cache/huggingface/hub", "Hugging Face models", .models),
            (".cache/whisper", "Whisper models", .models),
            (".codex/sessions", "Codex sessions", .conversations),
            (".codex/archived_sessions", "Archived Codex sessions", .conversations),
            (".claude/projects", "Claude project conversations", .conversations),
            (".local/share/opencode", "OpenCode data", .conversations),
            ("Library/Developer/Xcode/Archives", "Xcode archives", .archives)
        ]
        let scopes = safeScopes(projectRoots + customRoots)
        for (path, name, kind) in definitions {
            let url = home.appendingPathComponent(path)
            if isAllowed(url, scopes: scopes), metadata(url) != nil { locations.append(.init(url: url, name: name, kind: kind)) }
        }
        for root in applicationRoots where isAllowed(root, scopes: scopes) {
            for url in children(root).filter({ $0.pathExtension.lowercased() == "app" }) {
                if isAllowed(url, scopes: scopes), metadata(url) != nil {
                    locations.append(.init(url: url, name: url.deletingPathExtension().lastPathComponent, kind: .application))
                }
            }
        }
        // Bounded discovery only: never walk dependencies just to find SDKs or
        // VM disks, and never search the whole home or Data volume.
        var remaining = discoveryDirectoryLimit
        var discoveryLimited = false
        var queue = safeScopes(projectRoots).map { ($0, 0) }
        var cursor = 0
        let deadline = Date().addingTimeInterval(3)
        let skip = Set(CleanupKind.supported.map(\.directoryName) + [".git", "Library", "Applications", ".cache", "vendor", "dist"])
        while cursor < queue.count, remaining > 0, Date() < deadline {
            let (root, depth) = queue[cursor]; cursor += 1
            guard isAllowed(root, scopes: scopes), let info = metadata(root), isDirectory(info) else { continue }
            remaining -= 1
            if let kind = discoveredKind(root) {
                locations.append(.init(url: root, name: root.lastPathComponent, kind: kind)); continue
            }
            for child in children(root) {
                guard Date() < deadline else { discoveryLimited = true; break }
                guard isAllowed(child, scopes: scopes), let info = metadata(child) else { continue }
                if let kind = discoveredKind(child) {
                    locations.append(.init(url: child, name: child.lastPathComponent, kind: kind))
                } else if depth < 5, isDirectory(info), !skip.contains(child.lastPathComponent) {
                    if queue.count < discoveryDirectoryLimit { queue.append((child, depth + 1)) }
                    else { discoveryLimited = true }
                }
            }
        }
        for root in safeScopes(customRoots) where isAllowed(root, scopes: scopes) && metadata(root) != nil {
            locations.append(.init(url: root, name: root.lastPathComponent, kind: discoveredKind(root) ?? .custom, alwaysShow: true))
        }
        return (Self.withoutOverlaps(locations), discoveryLimited || cursor < queue.count)
    }

    func scan(projectRoots: [URL], customRoots: [URL], cancellation: CommandCancellation,
              onItem: @escaping @Sendable (LargeStorageItem, Int, Int) -> Void = { _, _, _ in }) -> Report {
        let discovery = discoverLocations(projectRoots: projectRoots, customRoots: customRoots)
        let locations = discovery.locations
        let scopes = safeScopes(projectRoots + customRoots)
        let deadline = Date().addingTimeInterval(maximumDuration)
        var remaining = maximumEntries, items: [LargeStorageItem] = [], checked = 0
        for location in locations {
            guard !cancellation.isCancelled, remaining > 0, Date() < deadline else { break }
            let item = measure(location, scopes: scopes, remaining: &remaining, deadline: deadline, cancellation: cancellation)
            checked += 1
            if item.bytes >= threshold || item.isPartial || location.alwaysShow {
                items.append(item)
            }
            onItem(item, checked, locations.count)
        }
        return Report(items: items.sorted { $0.bytes > $1.bytes }, checked: checked, discovered: locations.count,
                      limited: discovery.limited || checked < locations.count || items.contains(where: \.isPartial),
                      discoveryLimited: discovery.limited, date: Date())
    }

    static func withoutOverlaps(_ locations: [LargeStorageLocation]) -> [LargeStorageLocation] {
        var result: [LargeStorageLocation] = []
        let normalized = locations.map { LargeStorageLocation(url: URL(fileURLWithPath: StoragePrivacyPolicy.canonical($0.url.path)),
            name: $0.name, kind: $0.kind, alwaysShow: $0.alwaysShow) }
        for location in normalized.sorted(by: {
            if $0.url.path.count != $1.url.path.count { return $0.url.path.count < $1.url.path.count }
            return $0.alwaysShow && !$1.alwaysShow
        }) {
            if !result.contains(where: { contains($0.url.path, location.url.path) }) { result.append(location) }
        }
        // Prioritize VM/SDK/model data over trees of conversation or app files.
        let priority: [LargeStorageLocation.Kind: Int] = [.custom: 0, .installedData: 0, .virtualMachine: 0,
            .toolchain: 1, .models: 2, .archives: 3, .conversations: 4, .application: 5]
        return result.sorted {
            (priority[$0.kind] ?? 9, $0.name.localizedLowercase) < (priority[$1.kind] ?? 9, $1.name.localizedLowercase)
        }
    }

    private func discoveredKind(_ url: URL) -> LargeStorageLocation.Kind? {
        let name = url.lastPathComponent.lowercased()
        if name == ".espressif" || name.range(of: #"^\.?esp[-_]idf(?:[-_]\d[\w.-]*)?$"#, options: .regularExpression) != nil { return .toolchain }
        if ["qcow2", "vmdk", "vdi", "utm", "pvm", "vmwarevm", "sparsebundle", "sparseimage"].contains(url.pathExtension.lowercased()) { return .virtualMachine }
        if ["raw", "img"].contains(url.pathExtension.lowercased()), ["docker", "haos", "home-assistant"].contains(where: { url.lastPathComponent.lowercased().contains($0) }) { return .virtualMachine }
        return nil
    }

    private func safeScopes(_ roots: [URL]) -> [URL] {
        let broad = Set(["/", home.path, "/System/Volumes/Data", "/System", "/Users", "/Library", "/Volumes", "/Network", "/private", home.appendingPathComponent("Library").path] +
            ["Documents", "Desktop", "Downloads", "Music", "Pictures", "Movies"].map { home.appendingPathComponent($0).path })
        let canonicalBroad = Set(broad.map(StoragePrivacyPolicy.canonical))
        return roots.map { URL(fileURLWithPath: StoragePrivacyPolicy.canonical($0.path)) }.filter { !canonicalBroad.contains($0.path) }
    }
    func acceptsCustomRoot(_ url: URL) -> Bool {
        !safeScopes([url]).isEmpty && metadata(url).map(isDirectory) == true && isAllowed(url, scopes: safeScopes([url]))
    }
    private func isAllowed(_ url: URL, scopes: [URL]) -> Bool {
        let path = StoragePrivacyPolicy.canonical(url.path)
        guard !path.split(separator: "/").contains(where: { Self.mediaPackages.contains((String($0) as NSString).pathExtension.lowercased()) }) else { return false }
        let privacy = StoragePrivacyPolicy(home: home.path)
        return !privacy.isProtected(path) || scopes.contains { Self.contains($0.path, path) }
    }
    private static func contains(_ parent: String, _ path: String) -> Bool { parent == path || path.hasPrefix(parent + "/") }
    private func isDirectory(_ info: stat) -> Bool { info.st_mode & S_IFMT == S_IFDIR }
    /// Validate every ancestor: a known safe location must not redirect into a
    /// protected library through a symlink. No file contents are opened.
    private func metadata(_ url: URL) -> stat? {
        var path = "", info = stat()
        for component in StoragePrivacyPolicy.canonical(url.path).split(separator: "/") {
            path += "/" + component
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { return nil }
        }
        return info
    }
    private func children(_ url: URL) -> [URL] {
        guard let info = metadata(url), isDirectory(info) else { return [] }
        return (try? fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
    }

    private func measure(_ location: LargeStorageLocation, scopes: [URL], remaining: inout Int,
                         deadline: Date, cancellation: CommandCancellation) -> LargeStorageItem {
        var bytes: Int64 = 0, warnings = Set<String>(), seen = Set<String>()
        guard isAllowed(location.url, scopes: scopes), let rootInfo = metadata(location.url), let path = strdup(location.url.path) else {
            return .init(location: location, bytes: 0, date: Date(), warnings: ["Location is unavailable or redirected; not measured"])
        }
        defer { free(path) }
        let arguments: [UnsafeMutablePointer<CChar>?] = [path, nil]
        guard let stream = arguments.withUnsafeBufferPointer({ fts_open($0.baseAddress!, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) }) else {
            return .init(location: location, bytes: 0, date: Date(), warnings: ["Could not read this location"])
        }
        defer { fts_close(stream) }
        let sourceDeadline = min(deadline, Date().addingTimeInterval(perLocationDuration))
        let privacy = StoragePrivacyPolicy(home: home.path)
        let explicitlyProtectedRoot = privacy.isProtected(location.url.path)
        while let entry = fts_read(stream) {
            if cancellation.isCancelled || remaining <= 0 || Date() >= sourceDeadline {
                warnings.insert("Stopped before all files were measured"); break
            }
            remaining -= 1
            let value = entry.pointee
            // Check before descending, not per file: files within an accepted
            // directory cannot introduce another protected directory boundary.
            // This keeps million-file trees close to fts/du traversal speed.
            if Int32(value.fts_info) == FTS_D {
                let entryPath = String(cString: value.fts_path)
                let media = Self.mediaPackages.contains((entryPath as NSString).pathExtension.lowercased())
                if media || (!explicitlyProtectedRoot && privacy.isProtected(entryPath)) {
                    fts_set(stream, entry, FTS_SKIP)
                    warnings.insert("Skipped protected location: \(entryPath)"); continue
                }
            }
            switch Int32(value.fts_info) {
            case FTS_F, FTS_D:
                guard let info = value.fts_statp?.pointee else { continue }
                if info.st_dev != rootInfo.st_dev { fts_set(stream, entry, FTS_SKIP); warnings.insert("Skipped another volume: \(String(cString: value.fts_path))"); continue }
                if info.st_nlink > 1, !seen.insert("\(info.st_dev):\(info.st_ino)").inserted { continue }
                bytes += Int64(info.st_blocks) * 512
            case FTS_DNR, FTS_ERR, FTS_NS:
                warnings.insert("Unreadable: \(String(cString: value.fts_path))")
            default: break
            }
        }
        if errno != 0 { warnings.insert("Some file metadata could not be read") }
        return .init(location: location, bytes: bytes, date: Date(), warnings: warnings.sorted())
    }
}

@MainActor final class LargeStorageReviewModel: ObservableObject {
    @Published private(set) var items: [LargeStorageItem] = []
    @Published private(set) var isScanning = false
    @Published private(set) var checked = 0
    @Published private(set) var discovered = 0
    @Published private(set) var lastMeasured: Date?
    @Published private(set) var limited = false
    @Published private(set) var discoveryLimited = false
    @Published private(set) var notice: String?
    private let service: LargeStorageReviewService
    private let preferences: UserDefaults
    private var cancellation: CommandCancellation?
    init(service: LargeStorageReviewService = .init(), preferences: UserDefaults = .standard) {
        self.service = service; self.preferences = preferences
    }
    func refreshIfStale(projectRoots: [URL], now: Date = Date()) {
        if lastMeasured == nil || now.timeIntervalSince(lastMeasured!) >= 600 { refresh(projectRoots: projectRoots) }
    }
    func refresh(projectRoots: [URL]) {
        guard !isScanning else { return }
        isScanning = true; checked = 0; discovered = 0
        let cancellation = CommandCancellation(); self.cancellation = cancellation
        let custom = (preferences.stringArray(forKey: "largeStorageReviewFolders.v1") ?? []).map { URL(fileURLWithPath: $0) }
        let service = service
        let publish: @Sendable (LargeStorageItem, Int, Int) -> Void = { [weak self] item, checked, total in
            Task { @MainActor in
                guard let self, self.isScanning, self.cancellation === cancellation else { return }
                self.items.removeAll { $0.id == item.id }
                if item.bytes >= service.threshold || item.isPartial || item.location.alwaysShow { self.items.append(item) }
                self.items.sort { $0.bytes > $1.bytes }; self.checked = checked; self.discovered = total
            }
        }
        Task { [self] in
            let report = await Task.detached(priority: .utility) {
                service.scan(projectRoots: projectRoots, customRoots: custom, cancellation: cancellation, onItem: publish)
            }.value
            guard self.cancellation === cancellation else { return }
            items = report.items; checked = report.checked; discovered = report.discovered
            limited = report.limited; discoveryLimited = report.discoveryLimited; lastMeasured = report.date; isScanning = false
        }
    }
    func stop() { cancellation?.cancel() }
    func addFolder(projectRoots: [URL]) {
        guard !isScanning else { return }
        let panel = NSOpenPanel(); panel.title = "Choose a specific folder to review"; panel.prompt = "Add Folder"
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard service.acceptsCustomRoot(url) else {
            notice = "Choose a specific readable folder, not the whole home, a system root, a media library, or a symlink."
            return
        }
        notice = nil
        var roots = preferences.stringArray(forKey: "largeStorageReviewFolders.v1") ?? []
        let path = StoragePrivacyPolicy.canonical(url.path)
        if !roots.contains(path) { roots.append(path); preferences.set(roots, forKey: "largeStorageReviewFolders.v1") }
        refresh(projectRoots: projectRoots)
    }
    func removeFolder(_ item: LargeStorageItem, projectRoots: [URL]) {
        guard item.location.alwaysShow, !isScanning else { return }
        let roots = preferences.stringArray(forKey: "largeStorageReviewFolders.v1") ?? []
        preferences.set(roots.filter { StoragePrivacyPolicy.canonical($0) != item.location.url.path }, forKey: "largeStorageReviewFolders.v1")
        items.removeAll { $0.id == item.id }; refresh(projectRoots: projectRoots)
    }
    func reveal(_ item: LargeStorageItem) { NSWorkspace.shared.activateFileViewerSelecting([item.location.url]) }
}
