import SwiftUI
#if os(macOS)
import Sparkle
#endif

/// The whole app. The executable targets just call `JetApp.main()`.
public struct JetApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(JetAppDelegate.self) private var appDelegate
    private let updaterController: SPUStandardUpdaterController?
    #endif
    @State private var model = AppModel()

    public init() {
        #if os(macOS)
        let info = Bundle.main.infoDictionary ?? [:]
        if info["JetUpdaterEnabled"] as? String == "YES",
           let feed = info["SUFeedURL"] as? String, feed.hasPrefix("https://"),
           let key = info["SUPublicEDKey"] as? String, !key.isEmpty {
            updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        } else {
            updaterController = nil
        }
        #endif
    }

    public var body: some Scene {
        WindowGroup("Jet") {
            RootView()
                .environment(model)
                .jetCapture(model)
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(after: .textEditing) {
                FindCommands()
                Divider()
                Button("Word Count…") { model.session?.wordCountRequest += 1 }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
            }
            if let updaterController {
                CommandGroup(after: .appInfo) {
                    CheckForUpdatesView(updater: updaterController.updater)
                }
            }
            CommandMenu("Navigate") {
                Button("Command palette…") { model.session?.showCommandPalette = true }
                    .keyboardShortcut("k", modifiers: .command)
                    .disabled(model.session == nil)
                Button("Back") { model.session?.navigate(back: true) }
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(model.session?.backPaths.isEmpty != false)
                Button("Forward") { model.session?.navigate(back: false) }
                    .keyboardShortcut("]", modifiers: .command)
                    .disabled(model.session?.forwardPaths.isEmpty != false)
            }
        }
        #endif
    }
}

/// How the app asks, when it is about to quit or close its last window, whether any edit exists only in
/// memory. Connected by the root view; returns the notes whose edits are not on disk or in a recovery record.
@MainActor
final class AppLifecycle {
    static let shared = AppLifecycle()
    var protectEdits: () -> [String] = { [] }

    func connect(_ app: AppModel) {
        protectEdits = { [weak app] in app?.session?.protectEdits() ?? [] }
    }
}

#if os(macOS)
final class JetAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // Screenshot runs stay in the background so they never take keyboard focus from the user.
        if ProcessInfo.processInfo.environment["JET_SNAPSHOT"] == nil {
            NSApp.activate(ignoringOtherApps: true)
        }
        Self.snapshotIfRequested()
    }

    /// Debug aid: `JET_SNAPSHOT=/path/to.png` writes a picture of the app's own window a few seconds
    /// after launch (`JET_SNAPSHOT_DELAY`, default 4), then quits. Lets the UI be checked from a script
    /// without screen-recording access.
    private static func snapshotIfRequested() {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["JET_SNAPSHOT"] else { return }
        let delay = Double(environment["JET_SNAPSHOT_DELAY"] ?? "") ?? 4
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            // A sheet is its own window; capture it instead of the window it covers.
            let main = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.sheetParent == nil })
            if let window = main?.attachedSheet ?? main,
               let frameView = window.contentView?.superview ?? window.contentView,
               let bitmap = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
                frameView.cacheDisplay(in: frameView.bounds, to: bitmap)
                try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            exit(0)  // terminate(_:) waits on open sheets
        }
    }

    /// Files opened with Jet from Finder or dropped on its Dock icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { OpenRequests.shared.deliver(urls) }
        if ProcessInfo.processInfo.environment["JET_SNAPSHOT"] == nil { NSApp.activate(ignoringOtherApps: true) }
    }

    /// Stays running when closing the last window would lose an edit that is only in memory: a new window
    /// (the Dock icon) shows a banner for it.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        MainActor.assumeIsolated { AppLifecycle.shared.protectEdits().isEmpty }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let names = MainActor.assumeIsolated { AppLifecycle.shared.protectEdits() }
        guard !names.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Jet couldn’t save or back up some changes"
        alert.informativeText = "These notes have changes that exist only in memory:\n\n"
            + names.prefix(8).joined(separator: "\n") + (names.count > 8 ? "\n…" : "")
            + "\n\nReview them to save a copy, or quit and lose them."
        alert.addButton(withTitle: "Review")
        alert.addButton(withTitle: "Discard and Quit")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }
}
#endif

struct RootView: View {
    @Environment(AppModel.self) private var app

    private var cleanupStatus: String? {
        #if DEBUG
        app.uiTestCleanupStatus
        #else
        nil
        #endif
    }

    var body: some View {
        Group {
            if let status = cleanupStatus {
                // A UI test's cleanup launch reports its result here, since the app is a separate process.
                Text(status).accessibilityLabel(status).accessibilityIdentifier("ui-test-cleanup")
            } else if let session = app.session {
                VaultView(session: session)
                    .id(session.ref.id)
                    .task { app.importPending() }
            } else {
                WelcomeView()
            }
        }
        #if os(iOS)
        .onOpenURL { url in app.receive(url) }
        #else
        .onAppear {
            OpenRequests.shared.handler = { urls in app.receive(urls) }
            AppLifecycle.shared.connect(app)
        }
        // Reuse this scene for Finder file events delivered through the app delegate.
        .handlesExternalEvents(preferring: ["file://"], allowing: ["file://"])
        #endif
    }
}

extension View {
    /// Text fields for URLs, usernames and tokens: no autocorrect or capitalisation.
    func literalInput() -> some View {
        #if os(iOS)
        self.textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        self.autocorrectionDisabled()
        #endif
    }

    func inlineTitle() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}

#if os(macOS)
/// Edit > Find, as in other Mac apps. Each item goes down the responder chain as a text finder action,
/// so whatever has focus (a note's text view) shows its find bar and does the finding.
private struct FindCommands: View {
    var body: some View {
        Menu("Find") {
            item("Find…", .showFindInterface, "f")
            item("Find and Replace…", .showReplaceInterface, "f", [.command, .option])
            item("Find Next", .nextMatch, "g")
            item("Find Previous", .previousMatch, "g", [.command, .shift])
            item("Use Selection for Find", .setSearchString, "e")
        }
    }

    private func item(_ title: String, _ action: NSTextFinder.Action, _ key: KeyEquivalent,
                      _ modifiers: EventModifiers = .command) -> some View {
        Button(title) {
            // The text view reads the action from the sender's tag, as it does from a menu item's.
            let sender = NSMenuItem()
            sender.tag = action.rawValue
            NSApp.sendAction(#selector(NSResponder.performTextFinderAction(_:)), to: nil, from: sender)
        }
        .keyboardShortcut(key, modifiers: modifiers)
    }
}
#endif
