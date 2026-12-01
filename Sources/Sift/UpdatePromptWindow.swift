import AppKit
import SwiftUI

@MainActor final class UpdatePromptWindow: NSWindowController, NSWindowDelegate {
    private var suppressReminder = false
    private let onClose: (Bool) -> Void

    init(model: AppModel, release: UpdateRelease, onClose: @escaping (Bool) -> Void) {
        self.onClose = onClose
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 420),
                            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "\(model.applicationName) Update"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = false
        super.init(window: panel)
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: UpdatePromptView(model: model, release: release))
        panel.center()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func present() {
        // Called only following interaction with Sift. Never activate another
        // app or steal focus when a background update check completes.
        window?.makeKeyAndOrderFront(nil)
    }
    func closeQuietly() {
        suppressReminder = true
        close()
    }
    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil // Break the host view/model ownership cycle.
        onClose(!suppressReminder)
    }
}

struct UpdatePromptView: View {
    @ObservedObject var model: AppModel
    let release: UpdateRelease
    var applicationIcon: NSImage? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 13) {
                Image(nsImage: applicationIcon ?? SiftAssets.applicationIcon).resizable().scaledToFit().frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.isUpdateReady ? "Your update is ready" : "A new version is available").font(.headline)
                    Text("\(model.applicationName) \(model.installedVersion) → \(release.version)")
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if model.isUpdating {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Downloading and verifying…").font(.callout)
                }
                Text("Sift will restart after verification finishes. Cleanup is unavailable while updating.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if model.isPreparingUpdate {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Downloading and verifying in the background…").font(.callout)
                }
                Text(model.automaticallyInstallsUpdates
                     ? "You can continue cleaning. Installation waits until Sift has no open windows or running cleanups for a minute."
                     : "Automatic installation is off. This download may finish, but you choose when to install it.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Continue Using Sift") { model.dismissUpdatePrompt() }
            } else {
                Text("Install the latest improvements and fixes. Sift will quit and reopen after you approve the update.")
                    .font(.callout).foregroundStyle(.secondary)
                if case let .failed(message) = model.updateState {
                    Text(message).font(.caption).foregroundStyle(.orange).lineLimit(3).help(message)
                }
                Button("Release Notes") { model.openRelease(release) }.buttonStyle(.link).font(.caption)
                HStack(spacing: 10) {
                    Button("Skip This Version") { model.skipUpdateVersion(release) }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(model.updateReadyTitle) { model.installUpdate(release) }
                        .buttonStyle(.borderedProminent).tint(SiftChartStyle.accent)
                        .keyboardShortcut(.defaultAction).disabled(!model.canInstallUpdate(release))
                }
                HStack {
                    Spacer()
                    Button("Remind Me Tomorrow") { model.remindUpdateTomorrow(release) }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                        .keyboardShortcut(.cancelAction)
                }
            }
            if !model.isUpdating {
                Toggle("Automatically install updates", isOn: $model.automaticallyInstallsUpdates)
                    .toggleStyle(.checkbox).font(.caption)
                Text("Restart only after a minute with no open Sift window or cleanup running.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }.padding(22).frame(width: 420, alignment: .leading)
            .frame(minHeight: 420, alignment: .topLeading)
    }
}

/// Observe the actual menu window, not just SwiftUI onAppear (which can run
/// during preloading). Menu-bar panels can be key without activating their app.
struct UpdateInteractionMonitor: NSViewRepresentable {
    let allowsPrompt: Bool
    var onOpen: () -> Void = {}
    let onChange: (Bool, Bool) -> Void
    static func isInteracting(isVisible: Bool, isKey: Bool) -> Bool { isVisible && isKey }
    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.allowsPrompt = allowsPrompt
        view.onOpen = onOpen
        view.onChange = onChange
        return view
    }
    func updateNSView(_ view: MonitorView, context: Context) {
        view.allowsPrompt = allowsPrompt
        view.onOpen = onOpen
        view.onChange = onChange
        view.notifyLater()
    }
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        let callback = view.onChange
        DispatchQueue.main.async { callback?(false, true) }
    }
    final class MonitorView: NSView {
        var allowsPrompt = true
        var onOpen: (() -> Void)?
        var onChange: ((Bool, Bool) -> Void)?
        private var tokens: [NSObjectProtocol] = []
        private var visibilityObservation: NSKeyValueObservation?
        private weak var observedWindow: NSWindow?
        private var visibility = MenuWindowVisibility()
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window !== observedWindow else { notifyLater(); return }
            visibilityObservation?.invalidate()
            visibilityObservation = nil
            observedWindow = window
            visibility = MenuWindowVisibility()
            for token in tokens { NotificationCenter.default.removeObserver(token) }
            tokens = []
            if let window {
                // Visibility changes survive SwiftUI retaining/preloading its
                // menu content. Key-window notifications alone also fire when
                // Settings or an update panel takes focus, not just on opening.
                visibilityObservation = window.observe(\.isVisible, options: [.initial, .new]) { [weak self] window, change in
                    let visible = change.newValue ?? window.isVisible
                    MainActor.assumeIsolated { self?.recordVisibility(visible) }
                }
                for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didChangeOcclusionStateNotification] {
                    tokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                        Task { @MainActor [weak self] in self?.notifyLater() }
                    })
                }
                for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
                    tokens.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                        Task { @MainActor [weak self] in self?.notifyLater() }
                    })
                }
            }
            notifyLater()
        }
        private func recordVisibility(_ visible: Bool) {
            guard visibility.update(visible) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window?.isVisible == true else { return }
                self.onOpen?()
            }
        }
        func notifyLater() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.recordVisibility(self.window?.isVisible == true)
                self.onChange?(UpdateInteractionMonitor.isInteracting(isVisible: self.window?.isVisible == true,
                                                                      isKey: self.window?.isKeyWindow == true), self.allowsPrompt)
            }
        }
        deinit { for token in tokens { NotificationCenter.default.removeObserver(token) } }
    }
}

/// A visibility edge, not focus or view appearance, defines a menu opening.
struct MenuWindowVisibility {
    private(set) var isVisible = false
    mutating func update(_ visible: Bool) -> Bool {
        let opened = visible && !isVisible
        isVisible = visible
        return opened
    }
}
