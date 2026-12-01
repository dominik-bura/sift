import AppKit
import XCTest
@testable import Sift

final class MenuWindowRefreshTests: XCTestCase {
    func testOpeningEdgesRepeatButFocusAndRepeatedVisibilityDoNotCount() {
        var visibility = MenuWindowVisibility()
        XCTAssertFalse(visibility.update(false), "Preloaded hidden content must not refresh")
        XCTAssertTrue(visibility.update(true))
        XCTAssertFalse(visibility.update(true), "Repeated focus/occlusion notifications must not refresh again")
        XCTAssertFalse(visibility.update(false))
        XCTAssertTrue(visibility.update(true), "A retained window must refresh when reopened")
    }

    @MainActor func testNativeRetainedPanelReopeningInvokesRefreshWithoutViewReappearance() async throws {
        let panel = NSPanel(contentRect: NSRect(x: -10_000, y: -10_000, width: 100, height: 100),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let monitor = UpdateInteractionMonitor.MonitorView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        var opens = 0
        monitor.onOpen = { opens += 1 }
        panel.contentView = monitor
        defer { panel.orderOut(nil); panel.contentView = nil }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(opens, 0)
        panel.orderFrontRegardless()
        try await wait { opens == 1 }
        monitor.notifyLater(); monitor.notifyLater()
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(opens, 1, "Key and SwiftUI update notifications do not mean another opening")
        panel.orderOut(nil)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(panel.isVisible)
        panel.orderFrontRegardless()
        try await wait { opens == 2 }
        XCTAssertTrue(panel.contentView === monitor, "The same retained view handles both openings")
    }

    @MainActor private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Menu opening did not invoke refresh")
        throw CancellationError()
    }
}
