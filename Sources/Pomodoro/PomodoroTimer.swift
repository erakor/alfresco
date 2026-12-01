// PomodoroTimer.swift
//
// The pomodoro state machine: focus sessions, short breaks, a long break
// after every Config.pomodoroSessionsBeforeLongBreak sessions, plus pause,
// resume, skip and stop. Saved on every change, so relaunching or
// rebuilding the app mid-session keeps the countdown.

import AppKit

enum PomodoroPhase: String, Codable, Sendable {
    case focus
    case shortBreak
    case longBreak

    var isBreak: Bool { self != .focus }

    /// Its length from Config. A focus session can be given another one.
    var duration: TimeInterval {
        switch self {
        case .focus: return Config.pomodoroFocus
        case .shortBreak: return Config.pomodoroShortBreak
        case .longBreak: return Config.pomodoroLongBreak
        }
    }

    /// Its Config length in whole minutes.
    var minutes: Int { Int((duration / 60).rounded()) }

    var name: String {
        switch self {
        case .focus: return "Focus"
        case .shortBreak: return "Short break"
        case .longBreak: return "Long break"
        }
    }

    /// Its SF Symbol, in the menu bar and the launcher.
    var symbolName: String { isBreak ? "cup.and.saucer" : "timer" }
}

enum PomodoroState: Equatable, Sendable {
    case idle
    case running(PomodoroPhase, endsAt: Date)
    case paused(PomodoroPhase, remaining: TimeInterval)
    /// A phase that hasn't started, waiting for a click: the break after a
    /// focus session (Config.pomodoroAutoStartBreaks off), or one that came
    /// up while the Mac slept or the app was closed.
    case ready(PomodoroPhase)

    var phase: PomodoroPhase? {
        switch self {
        case .idle: return nil
        case .running(let phase, _), .paused(let phase, _), .ready(let phase): return phase
        }
    }

    /// Paused part way through; a phase that hasn't started is `.ready`.
    var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }
}

@MainActor
final class PomodoroTimer: NSObject {
    private(set) var state: PomodoroState = .idle
    /// Focus sessions finished since the last long break (or stop).
    private(set) var completedFocusSessions = 0
    /// When the last focus session that ran its full length ended, and how
    /// many did on that day (focusSessionsToday).
    private var lastFocusEnd: Date?
    private var focusSessionsOnLastDay = 0
    /// The current phase's whole length (a focus session's can be typed),
    /// for the menu's progress bar and the time a ready phase will run.
    /// Not read while idle.
    private(set) var phaseLength: TimeInterval = 0

    /// Called after every change, and every second while running: the menu
    /// bar item and the launcher's pomodoro view, in the order added.
    private var observers: [@MainActor () -> Void] = []
    /// Called when a phase runs out by itself (not on skip or stop). `state`
    /// already holds what comes next.
    var onPhaseEnd: ((PomodoroPhase) -> Void)?

    private var ticker: Timer?
    private let fileURL: URL
    /// The current time. Only the self-test passes another clock.
    private let now: @MainActor () -> Date
    /// Says which day a session ended on, for focusSessionsToday. The app's
    /// follows time zone changes (autoupdatingCurrent).
    private let calendar: Calendar
    /// Told the end date of every focus session that ran its full length,
    /// including one noticed at launch: the app's counts it in the usage
    /// stats (`/stats`).
    private let focusSessionFinished: @MainActor (Date) -> Void

    /// Saved in ~/Library/Application Support/Launcher, next to the
    /// clipboard history.
    override convenience init() {
        self.init(
            fileURL: ClipboardStore.directory.appendingPathComponent("pomodoro.json"),
            now: { Date() },
            wakeNotifications: NSWorkspace.shared.notificationCenter,
            focusSessionFinished: { UsageStats.shared.record(.pomodoroFocusCompleted, on: $0) })
    }

    /// `wakeNotifications` posts NSWorkspace.didWakeNotification. The self-test
    /// gives each timer its own center, so a wake reaches only that timer.
    init(
        fileURL: URL, now: @escaping @MainActor () -> Date, wakeNotifications: NotificationCenter,
        calendar: Calendar = .autoupdatingCurrent, focusSessionFinished: @escaping @MainActor (Date) -> Void = { _ in }
    ) {
        self.fileURL = fileURL
        self.now = now
        self.calendar = calendar
        self.focusSessionFinished = focusSessionFinished
        super.init()
        restore()
        // A Timer doesn't fire while the Mac sleeps; catch up as soon as it
        // wakes rather than on the next tick.
        wakeNotifications.addObserver(
            self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    /// `observer` runs after every change, and every second while running.
    func addObserver(_ observer: @escaping @MainActor () -> Void) {
        observers.append(observer)
    }

    // MARK: Commands

    /// Starts a focus session, replacing whatever runs now. The cycle count
    /// is kept, unless a long break was due or under way.
    func startFocus(minutes: Int? = nil) {
        completedFocusSessions = Self.cycleCountAtStart(completedFocusSessions)
        let duration = minutes.map { TimeInterval($0) * 60 } ?? PomodoroPhase.focus.duration
        phaseLength = duration
        transition(to: .running(.focus, endsAt: now().addingTimeInterval(duration)))
    }

    /// The cycle count a new focus session starts from: none once the long
    /// break was due or under way.
    nonisolated static func cycleCountAtStart(_ completed: Int) -> Int {
        completed >= Config.pomodoroSessionsBeforeLongBreak ? 0 : completed
    }

    /// Runs an alfresco://pomodoro/... command. False when it doesn't apply
    /// now (pausing a timer that isn't running), which the launcher beeps
    /// at; PomodoroCommand.preview says the same before Enter.
    @discardableResult
    func run(_ command: PomodoroCommand) -> Bool {
        switch command {
        case .toggle: toggle()
        case .start(let minutes): startFocus(minutes: minutes)
        case .pause: return pause()
        case .resume: return resume()
        case .skip: return skip()
        case .stop: return stop()
        }
        return true
    }

    /// What `command` would do now, for the launcher's hint.
    func preview(of command: PomodoroCommand?) -> PomodoroCommand.Preview {
        PomodoroCommand.preview(
            of: command, state: state, completedFocusSessions: completedFocusSessions, now: now())
    }

    /// Idle: starts a focus session. Running: pauses. Paused: resumes.
    func toggle() {
        switch state {
        case .idle: startFocus()
        case .running: pause()
        case .paused, .ready: resume()
        }
    }

    /// A phase whose end has already passed (the Mac just woke, or the tick
    /// hasn't fired yet) finishes instead of being paused with time left.
    @discardableResult
    func pause() -> Bool {
        guard case .running(let phase, let endsAt) = state else { return false }
        let left = endsAt.timeIntervalSince(now())
        if left <= 0 {
            finish(phase, alert: true, ranOutAt: endsAt)
        } else {
            transition(to: .paused(phase, remaining: max(1, left)))
        }
        return true
    }

    /// Runs a paused phase again, or starts a ready one.
    @discardableResult
    func resume() -> Bool {
        guard let phase = state.phase, let remaining = remaining(), state.isPaused || state == .ready(phase) else {
            return false
        }
        transition(to: .running(phase, endsAt: now().addingTimeInterval(remaining)))
        return true
    }

    /// Ends the current phase now, as if it had run out, but without the
    /// alert. A skipped focus session still counts towards the long break.
    @discardableResult
    func skip() -> Bool {
        guard let phase = state.phase else { return false }
        finish(phase, alert: false, ranOutAt: nil)
        return true
    }

    /// Back to idle, and the cycle starts over.
    @discardableResult
    func stop() -> Bool {
        guard state != .idle || completedFocusSessions > 0 else { return false }
        completedFocusSessions = 0
        transition(to: .idle)
        return true
    }

    // MARK: Reading

    /// Focus sessions that ran their full length and ended today (local
    /// time), whether the alert came or they ended during sleep or while
    /// the app was closed. Skipped ones don't count; stop doesn't reset it.
    var focusSessionsToday: Int {
        guard let lastFocusEnd, calendar.isDate(lastFocusEnd, inSameDayAs: now()) else { return 0 }
        return focusSessionsOnLastDay
    }

    /// Time left in the current phase; nil when idle.
    func remaining() -> TimeInterval? {
        switch state {
        case .idle: return nil
        case .running(_, let endsAt): return max(0, endsAt.timeIntervalSince(now()))
        case .paused(_, let remaining): return remaining
        case .ready: return phaseLength
        }
    }

    /// m:ss, rounded up so the last second reads 0:01 rather than 0:00.
    nonisolated static func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.up)))
        return String(format: "%ld:%02ld", total / 60, total % 60)
    }

    // MARK: Phases

    /// Moves on from `phase`: a focus session leads to a break (started
    /// right away when `autoStart` is on, otherwise ready), a break
    /// back to idle. `ranOutAt` is the phase's end date when it ran its full
    /// length, nil when it was skipped.
    private func finish(
        _ phase: PomodoroPhase, alert: Bool, autoStart: Bool = Config.pomodoroAutoStartBreaks, ranOutAt: Date?
    ) {
        switch phase {
        case .focus:
            completedFocusSessions += 1
            if let ranOutAt {
                countFocusSession(endedAt: ranOutAt)
                focusSessionFinished(ranOutAt)
            }
            let next: PomodoroPhase =
                completedFocusSessions >= Config.pomodoroSessionsBeforeLongBreak ? .longBreak : .shortBreak
            phaseLength = next.duration
            transition(
                to: autoStart
                    ? .running(next, endsAt: now().addingTimeInterval(next.duration))
                    : .ready(next))
        case .shortBreak:
            transition(to: .idle)
        case .longBreak:
            completedFocusSessions = 0
            transition(to: .idle)
        }
        if alert { onPhaseEnd?(phase) }
    }

    /// Counts a finished focus session on the day it ended (not the day it
    /// was noticed, after sleep or a relaunch). One ending on an earlier
    /// day than the last counted one is left out.
    private func countFocusSession(endedAt end: Date) {
        if let last = lastFocusEnd, calendar.isDate(last, inSameDayAs: end) {
            focusSessionsOnLastDay += 1
            lastFocusEnd = max(last, end)
        } else if lastFocusEnd.map({ end > $0 }) ?? true {
            lastFocusEnd = end
            focusSessionsOnLastDay = 1
        }
    }

    private func transition(to newState: PomodoroState) {
        state = newState
        updateTicker()
        save()
        notifyObservers()
    }

    private func notifyObservers() {
        for observer in observers { observer() }
    }

    /// A one-second timer, only while running. Restarted on each change so
    /// ticks line up with whole seconds of the countdown. Added in the common
    /// run loop mode so the menu bar title keeps counting while a menu is open.
    private func updateTicker() {
        ticker?.invalidate()
        ticker = nil
        guard case .running = state else { return }
        let timer = Timer(timeInterval: 1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    /// Time left is always worked out from the end date, so a late tick (or
    /// the Mac waking from sleep) just catches up.
    @objc private func tick() {
        guard case .running(let phase, let endsAt) = state else { return }
        if endsAt.timeIntervalSince(now()) <= 0 {
            finish(phase, alert: true, ranOutAt: endsAt)
        } else {
            notifyObservers()
        }
    }

    /// A phase that ran out during sleep ends right away, with its alert. If
    /// it ran out long ago (more than `lateWakeLimit`), it ends quietly and
    /// the next phase waits ready, as after a relaunch: an hours-old alert,
    /// or a break started unseen, helps no one. The ticker is restarted so
    /// its ticks line up with the countdown again.
    @objc private func systemDidWake() {
        if case .running(let phase, let endsAt) = state,
            now().timeIntervalSince(endsAt) > lateWakeLimit(for: phase)
        {
            finish(phase, alert: false, autoStart: false, ranOutAt: endsAt)
        } else {
            tick()
        }
        updateTicker()
    }

    /// How long after its end a phase still gets its alert on wake: the
    /// length of the break that follows a focus session, or of the break
    /// itself. Past that, the break would already be over.
    private func lateWakeLimit(for phase: PomodoroPhase) -> TimeInterval {
        switch phase {
        case .focus:
            let next: PomodoroPhase =
                completedFocusSessions + 1 >= Config.pomodoroSessionsBeforeLongBreak
                ? .longBreak : .shortBreak
            return next.duration
        case .shortBreak, .longBreak:
            return phase.duration
        }
    }

    #if SELFTEST
        func tickForSelfTest() { tick() }
    #endif

    // MARK: Saving

    private func save() {
        var stored = StoredPomodoro(
            phase: state.phase, completedFocusSessions: completedFocusSessions,
            lastFocusEnd: lastFocusEnd, focusSessionsOnLastDay: focusSessionsOnLastDay,
            phaseLength: phaseLength)
        switch state {
        case .idle: break
        case .running(_, let endsAt): stored.endsAt = endsAt
        case .paused(_, let remaining): stored.remaining = remaining
        case .ready: break  // a phase with neither
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(stored).write(to: fileURL, options: .atomic)
        } catch {
            NSLog("Launcher: could not save the pomodoro timer: \(error)")
        }
    }

    /// Picks up where the last run left off. A phase that ran out while the
    /// app wasn't running moves on quietly, and the next one waits ready
    /// rather than starting unseen.
    private func restore() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let stored = try? decoder.decode(StoredPomodoro.self, from: data) else { return }

        let longest = max(
            TimeInterval(PomodoroCommand.maxMinutes * 60),
            Config.pomodoroFocus, Config.pomodoroShortBreak, Config.pomodoroLongBreak
        )
        completedFocusSessions = min(max(0, stored.completedFocusSessions), Config.pomodoroSessionsBeforeLongBreak)
        // Older files have neither. A day holds at most 1440 one-minute sessions.
        if let end = stored.lastFocusEnd, let count = stored.focusSessionsOnLastDay, count > 0 {
            lastFocusEnd = end
            focusSessionsOnLastDay = min(count, 24 * 60)
        }

        switch (stored.phase, stored.endsAt, stored.remaining) {
        case (let phase?, let endsAt?, nil):
            let left = endsAt.timeIntervalSince(now())
            guard left <= longest else {
                state = .idle
                break
            }
            state = .running(phase, endsAt: endsAt)
            phaseLength = Self.restoredLength(stored.phaseLength, phase: phase, left: left, longest: longest)
            if left <= 0 {
                finish(phase, alert: false, autoStart: false, ranOutAt: endsAt)
            }
        case (let phase?, nil, let remaining?) where remaining > 0 && remaining <= longest:
            // Builds before `.ready` saved a waiting break as one paused at
            // its full length, and no phase length.
            if stored.phaseLength == nil, phase.isBreak, remaining >= phase.duration {
                state = .ready(phase)
                phaseLength = phase.duration
            } else {
                state = .paused(phase, remaining: remaining)
                phaseLength = Self.restoredLength(stored.phaseLength, phase: phase, left: remaining, longest: longest)
            }
        case (let phase?, nil, nil):
            // Not started, so it takes the phase's length as Config says now.
            state = .ready(phase)
            phaseLength = phase.duration
        default:
            state = .idle
        }
        updateTicker()
    }

    /// The saved length (absent in older files: the phase's Config one),
    /// never less than the time left nor more than any phase can last.
    private static func restoredLength(
        _ saved: TimeInterval?, phase: PomodoroPhase, left: TimeInterval, longest: TimeInterval
    ) -> TimeInterval {
        min(max(saved ?? phase.duration, left), longest)
    }
}

extension PomodoroTimer {
    /// The app's wiring: the menu bar item follows every change, and a phase
    /// that runs out by itself plays the alert.
    func connect(to statusItem: PomodoroStatusItem) {
        addObserver { [weak statusItem] in statusItem?.update() }
        onPhaseEnd = { [weak self] phase in
            guard let self else { return }
            PomodoroAlert.play(ended: phase, next: self.state)
        }
    }
}

/// pomodoro.json: the phase with its end date (running), its time left
/// (paused) or neither (ready), the cycle count, the day's finished focus sessions (absent
/// from files older builds wrote, which then read as none today) and the
/// phase's whole length.
private struct StoredPomodoro: Codable {
    var phase: PomodoroPhase?
    var endsAt: Date?
    var remaining: TimeInterval?
    var completedFocusSessions: Int
    var lastFocusEnd: Date?
    var focusSessionsOnLastDay: Int?
    /// Absent in files older builds wrote.
    var phaseLength: TimeInterval?
}
