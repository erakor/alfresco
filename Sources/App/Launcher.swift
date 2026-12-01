// Launcher.swift
//
// A lightweight, Spotlight-style URL launcher for macOS, with a 24-hour
// clipboard history. This file holds the app delegate and the entry point;
// the features live in the other folders under Sources/.
//
// - Runs as an accessory agent (no Dock icon). A small menu bar icon offers
//   "Open", "Clipboard History", "Edit Workflows…", "Launch at Login" and
//   "Quit"; turn it off
//   with Config.showMenuBarIcon.
// - Workflows (keyword -> URL) live in workflows.json and are reloaded
//   automatically, so adding one needs no rebuild.
// - alfresco:// workflow URLs run inside the app instead of being opened;
//   alfresco://pomodoro/... drives the pomodoro timer, alfresco://system/...
//   sleeps or locks the Mac, alfresco://stats shows the usage summary.
//
// Build:  ./build.sh   (or see README.md for a plain swiftc command)

import Cocoa

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private let workflowStore = WorkflowStore()
    private var launcher: LauncherController?
    private var clipboardStore: ClipboardStore?
    private var clipboardMonitor: ClipboardMonitor?
    private var clipboardPanel: ClipboardController?
    private var hotKeyManager: HotKeyManager?
    private var statusItem: NSStatusItem?
    private var pomodoro: PomodoroTimer?
    private var pomodoroStatusItem: PomodoroStatusItem?
    private var transitStatusItem: TransitStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        HTTPSession.removeLegacyCache()
        let pomodoro = PomodoroTimer()
        let pomodoroStatusItem = PomodoroStatusItem(timer: pomodoro)
        pomodoro.connect(to: pomodoroStatusItem)
        PomodoroAlert.registerActions { [weak pomodoro] in
            if let pomodoro { PomodoroAlert.startReadyBreak(on: pomodoro) }
        }
        self.pomodoro = pomodoro
        self.pomodoroStatusItem = pomodoroStatusItem

        // One provider for the launcher's `/transit` and the menu bar item,
        // so each shows what the other fetched.
        let transit = TransitProvider()
        let launcher = LauncherController(
            store: workflowStore, pomodoro: pomodoro, transit: transit,
            snippets: { [weak self] in self?.clipboardStore?.items ?? [] }
        ) { [weak self] url in
            self?.handleInternalURL(url) ?? false
        }
        self.launcher = launcher
        if Config.transitMenuBarItem, transit.station != nil {
            transitStatusItem = TransitStatusItem(provider: transit) { [weak launcher] in
                launcher?.show(prefill: CommandInput.typed(Config.transitKeyword))
            }
        }

        let store = ClipboardStore()
        let monitor = ClipboardMonitor(store: store)
        let clipboardPanel = ClipboardController(store: store, monitor: monitor)
        clipboardStore = store
        clipboardMonitor = monitor
        self.clipboardPanel = clipboardPanel
        monitor.start()

        if Config.showMenuBarIcon {
            setUpStatusItem()
        }

        let manager = HotKeyManager()
        hotKeyManager = manager

        var failed: [HotKey] = []
        if !manager.register(Config.hotKey, action: { [weak launcher] in launcher?.toggle() }) {
            failed.append(Config.hotKey)
        }
        if !manager.register(Config.clipboardHotKey, action: { [weak clipboardPanel] in clipboardPanel?.toggle() }) {
            failed.append(Config.clipboardHotKey)
        }
        if !failed.isEmpty {
            showHotKeyError(failed)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        clipboardStore?.saveNow()
        UsageStats.shared.saveNow()
        TypedAppPicks.shared.saveNow()
    }

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = MenuBarIcon.make()

        let menu = NSMenu()
        menu.addItem(menuItem("Open Launcher (\(Config.hotKey.display))", #selector(openLauncher)))
        menu.addItem(menuItem("Clipboard History (\(Config.clipboardHotKey.display))", #selector(openClipboardHistory)))
        menu.addItem(menuItem("Clear Clipboard History", #selector(clearClipboardHistory)))
        menu.addItem(menuItem("Start Pomodoro", #selector(startPomodoro)))
        menu.addItem(.separator())
        let workflows = NSMenuItem(title: "Workflows", action: nil, keyEquivalent: "")
        let workflowsMenu = NSMenu(title: "Workflows")
        workflowsMenu.delegate = self
        workflows.submenu = workflowsMenu
        menu.addItem(workflows)
        menu.addItem(menuItem("Edit Workflows…", #selector(editWorkflows)))
        menu.addItem(menuItem("Show Workflows in Finder", #selector(revealWorkflows)))
        if Config.usageTracking {
            menu.addItem(menuItem("Usage…", #selector(showUsage)))
        }
        if Config.learnTypedAppPicks {
            menu.addItem(menuItem("Forget Learned App Picks", #selector(forgetTypedAppPicks)))
        }
        menu.addItem(.separator())
        if LoginItem.isSupported {
            menu.addItem(menuItem("Launch at Login", #selector(toggleLaunchAtLogin)))
        }
        menu.addItem(
            NSMenuItem(title: "Quit Launcher", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu

        statusItem = item
    }

    private func menuItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func openLauncher() {
        launcher?.show()
    }

    @objc private func openClipboardHistory() {
        clipboardPanel?.show()
    }

    @objc private func clearClipboardHistory() {
        clipboardStore?.clear()
    }

    /// Empties typed-picks.json: the launcher goes back to ranking apps by
    /// name and total opens.
    @objc private func forgetTypedAppPicks() {
        TypedAppPicks.shared.forgetAll()
    }

    @objc private func toggleLaunchAtLogin() {
        LoginItem.toggle()
    }

    @objc private func startPomodoro() {
        PomodoroAlert.requestPermission()
        pomodoro?.startFocus()
    }

    /// Runs an alfresco:// URL from workflows.json. False (the launcher
    /// beeps) for an unknown URL, or a command that doesn't apply now, like
    /// pausing a timer that isn't running.
    private func handleInternalURL(_ url: URL) -> Bool {
        switch InternalURL.feature(of: url) {
        case SystemCommand.feature: return SystemCommand(url: url)?.run() ?? false
        case PomodoroCommand.feature: return handlePomodoroURL(url)
        case StatsCommand.feature: return handleStatsURL(url)
        case SnippetCommand.feature: return handleSnippetURL(url)
        default: return false
        }
    }

    /// alfresco://snippet/<name> (`/snip sig`): pastes the pinned clip with
    /// that name into the app underneath once the launcher has closed.
    private func handleSnippetURL(_ url: URL) -> Bool {
        guard let name = SnippetCommand.name(of: url), let launcher, let clipboardPanel else { return false }
        return clipboardPanel.pasteSnippet(named: name, closing: launcher)
    }

    /// `/stats`: the launcher showed the last days; Enter opens the Usage…
    /// summary, once the launcher has closed (the alert is modal).
    private func handleStatsURL(_ url: URL) -> Bool {
        guard Config.usageTracking, StatsCommand.isSummary(url) else { return false }
        Task { @MainActor in self.showUsage() }
        return true
    }

    private func handlePomodoroURL(_ url: URL) -> Bool {
        guard let pomodoro, let command = PomodoroCommand(url: url) else { return false }
        // Asked once, before the first session's alert would need it.
        switch command {
        case .start: PomodoroAlert.requestPermission()
        case .toggle where pomodoro.state == .idle: PomodoroAlert.requestPermission()
        default: break
        }
        return pomodoro.run(command)
    }

    // MARK: NSMenuItemValidation

    /// "Start Pomodoro" is only offered while no session is under way; the
    /// pomodoro's own menu bar item handles a running one. "Launch at Login"
    /// shows its current state (a dash while it waits for approval), and can
    /// only be turned on in an installed copy.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(startPomodoro) {
            return pomodoro?.state == .idle
        }
        if menuItem.action == #selector(forgetTypedAppPicks) {
            return !TypedAppPicks.shared.isEmpty
        }
        if menuItem.action == #selector(toggleLaunchAtLogin) {
            let state = LoginItem.state
            let installed = LoginItem.isInstalled
            menuItem.state = state.controlState
            menuItem.toolTip = LoginItem.toolTip(state: state, installed: installed)
            return LoginItem.canToggle(state: state, installed: installed)
        }
        return true
    }

    #if SELFTEST
        /// Lets the self-test check validateMenuItem against its own timer,
        /// without the rest of applicationDidFinishLaunching.
        func useForSelfTest(pomodoro: PomodoroTimer) { self.pomodoro = pomodoro }
        static let startPomodoroAction = #selector(startPomodoro)
    #endif

    // MARK: NSMenuDelegate

    /// Rebuilds the Workflows submenu each time it opens, so it always
    /// matches workflows.json.
    func menuNeedsUpdate(_ menu: NSMenu) {
        workflowStore.reloadIfNeeded()
        menu.removeAllItems()

        let workflows = workflowStore.current.workflows
        if workflows.isEmpty {
            let empty = NSMenuItem(title: "No workflows yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        for workflow in workflows {
            let item = NSMenuItem(
                title: "\(workflow.keywords.map(CommandInput.typed).joined(separator: ", "))  \(workflow.title)",
                action: #selector(startWorkflow(_:)),
                keyEquivalent: ""
            )
            item.target = self
            // What to type: "/pr " for a workflow that needs an argument,
            // the keyword alone otherwise.
            item.representedObject = workflow.keywords.first
                .map { Suggestion(keyword: $0, workflow: workflow).completion }
            if let help = workflow.help {
                if #available(macOS 14.4, *) {
                    item.subtitle = help
                } else {
                    item.toolTip = help
                }
            }
            menu.addItem(item)
        }
    }

    /// Opens the launcher with the workflow's keyword already typed.
    @objc private func startWorkflow(_ sender: NSMenuItem) {
        guard let prefill = sender.representedObject as? String else { return }
        launcher?.show(prefill: prefill)
    }

    /// Opens workflows.json in the default editor for JSON files. Changes are
    /// picked up the next time the launcher opens.
    @objc private func editWorkflows() {
        workflowStore.ensureFileExists()
        NSWorkspace.shared.open(workflowStore.fileURL)
    }

    @objc private func revealWorkflows() {
        workflowStore.ensureFileExists()
        NSWorkspace.shared.activateFileViewerSelecting([workflowStore.fileURL])
    }

    /// The last UsageStats.summaryDays days, with a button to the file itself.
    @objc private func showUsage() {
        let stats = UsageStats.shared
        stats.saveNow()
        let alert = NSAlert()
        alert.messageText = "Usage, last \(UsageStats.summaryDays) days"
        alert.informativeText = stats.summary(days: UsageStats.summaryDays)
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Show File in Finder")
        if alert.runModalInFront() == .alertSecondButtonReturn {
            if FileManager.default.fileExists(atPath: stats.fileURL.path) {
                NSWorkspace.shared.activateFileViewerSelecting([stats.fileURL])
            } else {
                NSWorkspace.shared.open(stats.fileURL.deletingLastPathComponent())
            }
        }
    }

    private func showHotKeyError(_ hotKeys: [HotKey]) {
        let names = hotKeys.map(\.display).joined(separator: " and ")
        let alert = NSAlert()
        alert.messageText = "Could not register \(names)"
        alert.informativeText = """
            Another app may already use \(hotKeys.count == 1 ? "this shortcut" : "these shortcuts"), \
            or macOS rejected \(hotKeys.count == 1 ? "it" : "them"). Change Config.hotKey or \
            Config.clipboardHotKey in Sources/App/Config.swift and rebuild.
            """
        alert.runModalInFront()
    }
}

@main
enum LauncherApp {
    @MainActor
    static func main() {
        // Owner-only from the moment anything is created: the clipboard
        // history, its images, usage.json. Setting 0600 after a save left a
        // moment where an atomic write's temporary file had the default 0644.
        umask(0o077)

        // `Launcher --check [file ...]` checks workflows files (by default
        // the one the app would read) and exits. Before the single-instance
        // lock, so it also works while the app runs, and on CI.
        // `Launcher --lock-path` prints the single-instance lock file, which
        // install.sh uses to find every running copy, then exits.
        if CommandLine.arguments.contains("--lock-path") {
            print(lockFileURL.path)
            exit(0)
        }

        if let index = CommandLine.arguments.firstIndex(of: "--check") {
            let paths = CommandLine.arguments.dropFirst(index + 1)
            let source = Config.workflowsSource
            if paths.isEmpty, source.isFallback, !FileManager.default.fileExists(atPath: source.url.path) {
                // Not an error: the app writes Config.defaultWorkflowsJSON
                // there when it starts (and that is checked by the self-test).
                print("\(source.url.path): OK (not created yet; the app writes the default file there when it starts)")
                exit(0)
            }
            let files =
                paths.isEmpty
                ? [(name: source.url.path, url: source.url)]
                : paths.map { (name: $0, url: URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)) }
            exit(WorkflowCheck.run(files))
        }

        #if SELFTEST
            // Never returns: runs the suite inside a real NSApplication and exits.
            if let index = CommandLine.arguments.firstIndex(of: "--self-test") {
                let rest = CommandLine.arguments.dropFirst(index + 1)
                SelfTest.main(suite: rest.first ?? "unit")
            }
        #endif

        // Two copies (say ./Launcher and build/Launcher.app) would fight over
        // the hotkeys and overwrite each other's clipboard history, so a
        // second copy quits. exit(0) also keeps a LaunchAgent's KeepAlive
        // from restarting it.
        guard acquireSingleInstanceLock() else {
            FileHandle.standardError.write(Data("Launcher is already running; quit it first.\n".utf8))
            NSLog("Launcher: another copy is already running, exiting")
            exit(0)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

extension LauncherApp {
    /// Held by every running copy; install.sh reads it with --lock-path.
    @MainActor
    static var lockFileURL: URL {
        ClipboardStore.directory.appendingPathComponent("launcher.lock")
    }

    /// Takes an exclusive lock on a file in the shared support folder and holds
    /// it until the process exits (the descriptor is never closed; the system
    /// releases the lock on exit, including a crash). False if another copy
    /// holds it.
    @MainActor
    static func acquireSingleInstanceLock() -> Bool {
        try? ClipImageFile.createPrivateDirectory(ClipboardStore.directory)
        let path = lockFileURL.path
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        // If the lock file can't be opened, run anyway rather than not at all.
        guard descriptor >= 0 else { return true }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return true }
        close(descriptor)
        return false
    }
}
