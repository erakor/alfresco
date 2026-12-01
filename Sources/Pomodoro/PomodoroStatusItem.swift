// PomodoroStatusItem.swift
//
// The menu bar countdown. Its own status item, shown only while a session
// or break is under way (whatever Config.showMenuBarIcon says). Its menu
// opens on a timer face (PomodoroMenuView), then the thing to do now
// (start the break, pause or resume), skipping ahead, and stop.

import Cocoa

@MainActor
final class PomodoroStatusItem: NSObject {
    private let timer: PomodoroTimer
    private var item: NSStatusItem?
    /// Built once and handed to each new status item: a menu item can only
    /// belong to one menu.
    private let menu = NSMenu()
    /// The timer face (PomodoroMenuView). Its title, not drawn, is the
    /// headline, for VoiceOver and the self-test.
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let face = PomodoroMenuView(frame: .zero)
    /// Start, pause or resume the phase, depending on its state.
    private let primaryItem = NSMenuItem(title: "Pause Focus", action: nil, keyEquivalent: "")
    /// "Skip to Break" during focus, back to focus during a break.
    private let nextItem = NSMenuItem(title: "Skip to Break", action: nil, keyEquivalent: "")
    private let stopItem = NSMenuItem(title: "Stop Pomodoro", action: nil, keyEquivalent: "")
    /// The phase whose icon the button shows, so it is only set on change.
    private var shownPhase: PomodoroPhase?

    #if SELFTEST
        // What the menu bar shows, for the self-test.
        var isShown: Bool { item != nil }
        var symbolName: String? { shownPhase?.symbolName }
        var buttonTitle: String? { item?.button?.title }
        var appearsDisabled: Bool { item?.button?.appearsDisabled ?? false }
        var menuTitles: [String] { menu.items.map(\.title) }
        var menuForSelfTest: NSMenu { menu }
        var faceForSelfTest: PomodoroMenuView { face }
    #endif

    init(timer: PomodoroTimer) {
        self.timer = timer
        super.init()
        buildMenu()
        update()
    }

    /// Shows, refreshes or removes the item to match the timer. Called on
    /// every timer change, including each second while it runs.
    func update() {
        guard let phase = timer.state.phase, let remaining = timer.remaining() else {
            if let item {
                NSStatusBar.system.removeStatusItem(item)
                self.item = nil
                shownPhase = nil
            }
            return
        }

        let item = self.item ?? makeStatusItem()
        guard let button = item.button else { return }
        if shownPhase != phase {
            button.image = NSImage(systemSymbolName: phase.symbolName, accessibilityDescription: phase.name)
            button.imagePosition = .imageLeading
            shownPhase = phase
        }
        let state = timer.state
        if state.isWaitingBreak {
            // A call to action rather than a frozen clock: the break is
            // ready and waits for a click.
            button.title = " Start Break"
            button.appearsDisabled = false
        } else {
            button.title = " " + PomodoroTimer.format(remaining)
            button.appearsDisabled = state.isPaused
        }
        let headline = Self.headline(
            state: state, remaining: remaining, completedFocusSessions: timer.completedFocusSessions)
        // Set only on change: a new tool tip dismisses the one being read.
        if statusLine.title != headline {
            button.toolTip = headline
            statusLine.title = headline
        }
        var endTime: String?
        if case .running(_, let endsAt) = state { endTime = Self.endTimeFormatter.string(from: endsAt) }
        if let content = PomodoroMenuContent(
            state: state, remaining: remaining, phaseLength: timer.phaseLength,
            completedFocusSessions: timer.completedFocusSessions, endTime: endTime)
        {
            face.show(content)
        }

        let primary = Self.primaryAction(state: state)
        setItem(primaryItem, title: primary.title, symbol: primary.symbol)
        setItem(
            nextItem, title: phase == .focus ? "Skip to Break" : Self.focusNowTitle(state: state),
            symbol: "forward.end.fill")
    }

    /// The status line, also the button's tool tip: where the cycle is and
    /// what comes next, e.g. "Focus 2 of 4 · ends at 14:32" or "Focus 2 of 4
    /// done · 5 min break up next".
    static func headline(state: PomodoroState, remaining: TimeInterval, completedFocusSessions: Int) -> String {
        guard let phase = state.phase else { return "Pomodoro" }
        let total = Config.pomodoroSessionsBeforeLongBreak
        let left = PomodoroTimer.format(remaining)
        var endTime: String?
        if case .running(_, let endsAt) = state { endTime = endTimeFormatter.string(from: endsAt) }
        switch phase {
        case .focus:
            let name = "Focus \(min(completedFocusSessions + 1, total)) of \(total)"
            if let endTime { return "\(name) · ends at \(endTime)" }
            return "\(name) · paused, \(left) left"
        case .shortBreak, .longBreak:
            if state.isWaitingBreak {
                let done = phase == .longBreak ? "Cycle done" : "Focus \(completedFocusSessions) of \(total) done"
                return "\(done) · \(phase.minutes) min \(phase.noun) up next"
            }
            if let endTime {
                return phase == .longBreak
                    ? "\(phase.name) · ends at \(endTime)" : "\(phase.name) · back to focus at \(endTime)"
            }
            return "\(phase.name) · paused, \(left) left"
        }
    }

    /// The first menu item, the one thing to do now: start a waiting break,
    /// resume a paused phase or pause a running one.
    static func primaryAction(state: PomodoroState) -> (title: String, symbol: String) {
        guard let phase = state.phase else { return ("Start Focus", "play.fill") }
        let name = phase == .focus ? "Focus" : phase == .longBreak ? "Long Break" : "Break"
        if state.isWaitingBreak { return ("Start \(phase.minutes) min \(name)", "play.fill") }
        if state.isPaused { return ("Resume \(name)", "play.fill") }
        return ("Pause \(name)", "pause.fill")
    }

    /// The second item during a break: back to work without waiting.
    static func focusNowTitle(state: PomodoroState) -> String {
        state.isWaitingBreak ? "Skip Break, Start Focus" : "Start Focus Now"
    }

    private static let endTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        formatter.timeZone = .autoupdatingCurrent
        return formatter
    }()

    /// Sets a menu item's title and symbol, only when they change.
    private func setItem(_ item: NSMenuItem, title: String, symbol: String) {
        if item.title != title { item.title = title }
        if item.image?.accessibilityDescription != symbol {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: symbol)
        }
    }

    private func makeStatusItem() -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Digits of equal width, so the item doesn't wobble as it counts down.
        item.button?.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        item.menu = menu
        self.item = item
        return item
    }

    private func buildMenu() {
        // The menu sizes itself to the view's frame, which `show` sets.
        statusLine.view = face
        menu.addItem(statusLine)
        menu.addItem(.separator())
        for (menuItem, action) in [
            (primaryItem, #selector(togglePause)),
            (nextItem, #selector(goToNext)),
            (stopItem, #selector(stop)),
        ] {
            menuItem.target = self
            menuItem.action = action
            menu.addItem(menuItem)
        }
        stopItem.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "stop.fill")
    }

    @objc private func togglePause() {
        if timer.state.isPaused {
            timer.resume()
        } else {
            timer.pause()
        }
    }

    /// Focus: on to the break. A break: a new focus session right away
    /// (startFocus replaces it, keeping the cycle count).
    @objc private func goToNext() {
        if timer.state.phase == .focus {
            timer.skip()
        } else {
            timer.startFocus()
        }
    }

    @objc private func stop() {
        timer.stop()
    }
}
