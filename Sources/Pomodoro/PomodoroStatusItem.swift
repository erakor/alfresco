// PomodoroStatusItem.swift
//
// The menu bar countdown. Its own status item, shown only while a session
// or break is under way (whatever Config.showMenuBarIcon says). Its menu
// opens on a timer face (PomodoroMenuView), then the thing to do now
// (start the break, pause or resume), skipping ahead, and stop.

import Cocoa

@MainActor
final class PomodoroStatusItem: NSObject, NSMenuDelegate {
    private let timer: PomodoroTimer
    private var item: NSStatusItem?
    /// Built once and handed to each new status item: a menu item can only
    /// belong to one menu.
    private let menu = NSMenu()
    /// The timer face (PomodoroMenuView). Its title, not drawn, is the
    /// headline, for VoiceOver and the self-test.
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let face = PomodoroMenuView()
    /// Start, pause or resume the phase, depending on its state.
    private let primaryItem = NSMenuItem(title: "Pause Focus", action: nil, keyEquivalent: "")
    /// "Skip to Break" during focus, back to focus during a break.
    private let nextItem = NSMenuItem(title: "Skip to Break", action: nil, keyEquivalent: "")
    private let stopItem = NSMenuItem(title: "Stop Pomodoro", action: nil, keyEquivalent: "")
    /// The phase whose icon the button shows, so it is only set on change.
    private var shownPhase: PomodoroPhase?
    /// What the headline and the menu items were made for: they change only
    /// with it, not on every tick.
    private var shownKey: ShownKey?
    /// The face follows each tick only while it can be seen.
    private var isMenuOpen = false

    private struct ShownKey: Equatable {
        var state: PomodoroState
        var completedFocusSessions: Int
        /// As shown, so a time zone change rebuilds the headline.
        var endTime: String?
    }

    #if SELFTEST
        // What the menu bar shows, for the self-test.
        var isShown: Bool { item != nil }
        var symbolName: String? { shownPhase?.symbolName }
        var buttonTitle: String? { item?.button?.title }
        var appearsDisabled: Bool { item?.button?.appearsDisabled ?? false }
        var menuTitles: [String] { menu.items.map(\.title) }
        var menuForSelfTest: NSMenu { menu }
        var faceForSelfTest: PomodoroMenuView { face }
        func openForSelfTest() { menuWillOpen(menu) }
        func closeForSelfTest() { menuDidClose(menu) }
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
                shownKey = nil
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
        if case .ready = state {
            // A call to action rather than a frozen clock.
            button.title = phase == .focus ? " Start Focus" : " Start Break"
            button.appearsDisabled = false
        } else {
            button.title = " " + PomodoroTimer.format(remaining)
            button.appearsDisabled = state.isPaused
        }
        if isMenuOpen { showFace() }

        // A running phase's state holds its end date, so this is once per
        // change, not per tick.
        let key = ShownKey(
            state: state, completedFocusSessions: timer.completedFocusSessions, endTime: state.endTimeText)
        guard key != shownKey else { return }
        shownKey = key
        let headline = Self.headline(
            state: state, remaining: remaining, completedFocusSessions: key.completedFocusSessions,
            endTime: key.endTime)
        button.toolTip = headline
        statusLine.title = headline
        let primary = Self.primaryAction(state: state, phase: phase)
        primaryItem.title = primary.title
        primaryItem.image = NSImage(systemSymbolName: primary.symbol, accessibilityDescription: nil)
        switch (phase, state) {
        case (.focus, _): nextItem.title = "Skip to Break"
        case (_, .ready): nextItem.title = "Skip Break, Start Focus"
        default: nextItem.title = "Start Focus Now"
        }
    }

    private func showFace() {
        let state = timer.state
        guard let remaining = timer.remaining(),
            let content = PomodoroMenuContent(
                state: state, remaining: remaining, phaseLength: timer.phaseLength,
                completedFocusSessions: timer.completedFocusSessions, endTime: state.endTimeText)
        else { return }
        face.show(content)
    }

    // MARK: Menu

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
        showFace()
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
    }

    /// The status line, also the button's tool tip: where the cycle is and
    /// what comes next, e.g. "Focus 2 of 4 · ends at 14:32" or "Focus 2 of 4
    /// done · 5 min break up next".
    /// `endTime` is a running phase's end as shown.
    static func headline(
        state: PomodoroState, remaining: TimeInterval, completedFocusSessions: Int, endTime: String?
    ) -> String {
        guard let phase = state.phase else { return "Pomodoro" }
        let total = Config.pomodoroSessionsBeforeLongBreak
        let left = PomodoroTimer.format(remaining)
        switch phase {
        case .focus:
            let name = "Focus \(min(completedFocusSessions + 1, total)) of \(total)"
            if case .ready = state { return "\(name) · \(PomodoroTimer.format(remaining)) up next" }
            if let endTime { return "\(name) · ends at \(endTime)" }
            return "\(name) · paused, \(left) left"
        case .shortBreak, .longBreak:
            if case .ready = state {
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

    /// The first menu item, the one thing to do now: start a waiting or
    /// paused break, resume a paused focus session or pause a running phase.
    static func primaryAction(state: PomodoroState, phase: PomodoroPhase) -> (title: String, symbol: String) {
        let name = phase == .focus ? "Focus" : phase == .longBreak ? "Long Break" : "Break"
        switch state {
        case .ready: return ("Start \(phase.minutes) min \(name)", "play.fill")
        case .paused: return (phase.isBreak ? "Start \(name)" : "Resume \(name)", "play.fill")
        case .running, .idle: return ("Pause \(name)", "pause.fill")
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
        menu.delegate = self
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
        nextItem.image = NSImage(systemSymbolName: "forward.end.fill", accessibilityDescription: nil)
        stopItem.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: nil)
    }

    // Through PomodoroCommand, like the launcher, so both act alike in
    // every state.

    @objc private func togglePause() {
        timer.run(.toggle)
    }

    /// Focus: on to the break. A break: a new focus session right away
    /// (it replaces the break, keeping the cycle count).
    @objc private func goToNext() {
        timer.run(timer.state.phase == .focus ? .skip : .start(minutes: nil))
    }

    @objc private func stop() {
        timer.run(.stop)
    }
}
