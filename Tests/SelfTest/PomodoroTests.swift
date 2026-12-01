// PomodoroTests.swift
//
// The pomodoro timer at run time: the menu bar item, the alert's sound and
// notification, restoring pomodoro.json, and catching up after sleep. The
// timer runs on a test clock, so nothing waits real minutes.

import Cocoa
import UserNotifications

/// A clock the self-test moves by hand (also used by PomodoroViewTests).
@MainActor
final class TestClock {
    var date: Date

    /// 2027-01-15 08:00 UTC by default.
    init(_ date: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        self.date = date
    }

    func advance(_ seconds: TimeInterval) {
        date = date.addingTimeInterval(seconds)
    }
}

/// Stands in for NSSound and UNUserNotificationCenter.
@MainActor
private final class AlertRecorder: PomodoroAlertSink {
    var sounds: [String] = []
    var notifications: [(title: String, body: String, startBreak: Bool)] = []

    func playSound(named name: String) {
        sounds.append(name)
    }

    func notify(title: String, body: String, startBreak: Bool) {
        notifications.append((title: title, body: body, startBreak: startBreak))
    }

    func reset() {
        sounds = []
        notifications = []
    }
}

@MainActor
enum PomodoroTests {
    private static let recorder = AlertRecorder()
    /// One notification per alert inside the bundle, none in a plain binary.
    private static var notificationsPerAlert: Int { PomodoroAlert.notificationsAvailableForSelfTest ? 1 : 0 }

    static func run() {
        PomodoroAlert.sink = recorder
        alertResources()
        messages()
        statusItemFollowsTimer()
        startBreakButton()
        menuFace()
        naturalPhaseEnds()
        pauseAfterTheEnd()
        wakeFromSleep()
        restoreFromFile()
        startMenuItemValidation()
    }

    // MARK: Helpers

    /// Each timer gets its own wake notification center, so a wake posted
    /// for one check never reaches a timer another check left behind.
    private static func makeTimer(
        _ clock: TestClock, file: URL? = nil, wakeNotifications: NotificationCenter = NotificationCenter()
    ) -> PomodoroTimer {
        PomodoroTimer(
            fileURL: file ?? SelfTest.scratchFile("pomodoro"), now: { clock.date },
            wakeNotifications: wakeNotifications)
    }

    private static func title(_ seconds: TimeInterval) -> String {
        " " + PomodoroTimer.format(seconds)
    }

    /// Picks a menu item the way a click does.
    private static func perform(_ item: PomodoroStatusItem, _ title: String) {
        let menu = item.menuForSelfTest
        guard let index = menu.items.firstIndex(where: { $0.title == title }) else {
            check("status item: menu has \"\(title)\"", false, "menu is \(item.menuTitles)")
            return
        }
        menu.performActionForItem(at: index)
    }

    // MARK: Alert

    private static func alertResources() {
        // Set by run-self-tests.sh, so a plain binary mistaken for a bundled
        // one (or the reverse) fails instead of skipping the other branch.
        if let expected = ProcessInfo.processInfo.environment["SELFTEST_EXPECT_BUNDLE"] {
            let bundled = expected == "1"
            check(
                "run: \(bundled ? "inside" : "outside") an app bundle, as expected",
                PomodoroAlert.notificationsAvailableForSelfTest == bundled,
                "bundle ID is \(Bundle.main.bundleIdentifier ?? "nil")")
            if bundled {
                check(
                    "run: the test bundle has its own bundle ID",
                    Bundle.main.bundleIdentifier == "local.launcher.selftest",
                    "got \(Bundle.main.bundleIdentifier ?? "nil")")
            }
        }
        check(
            "alert: the sound \"\(Config.pomodoroSound)\" exists on this Mac",
            NSSound(named: NSSound.Name(Config.pomodoroSound)) != nil)
        if PomodoroAlert.notificationsAvailableForSelfTest {
            // Raises an Objective-C exception (and crashes the run) when the
            // bundle isn't set up for notifications.
            _ = UNUserNotificationCenter.current()
            check("alert: UNUserNotificationCenter is reachable inside the bundle", true)
            // The delegate and the Start Break category, as at launch.
            PomodoroAlert.registerActions {}
            check(
                "alert: the notification center keeps the pomodoro delegate",
                UNUserNotificationCenter.current().delegate != nil)
        } else {
            check("alert: notifications are off in a plain binary", Bundle.main.bundleIdentifier == nil)
        }
    }

    private static func messages() {
        let later = Date(timeIntervalSince1970: 1_800_000_000)
        func expect(_ name: String, _ phase: PomodoroPhase, _ next: PomodoroState, _ title: String, _ body: String) {
            let message = PomodoroAlert.messageForSelfTest(ended: phase, next: next)
            check(
                "message: \(name)", message.title == title && message.body == body,
                "got \"\(message.title)\" / \"\(message.body)\"")
        }
        expect(
            "focus, then a running break", .focus, .running(.shortBreak, endsAt: later),
            "Focus session done", "Time for a \(PomodoroPhase.shortBreak.minutes) min break.")
        expect(
            "focus, then a ready break", .focus, .ready(.shortBreak),
            "Focus session done", "Your \(PomodoroPhase.shortBreak.minutes) min break is waiting in the menu bar.")
        expect(
            "focus, then a running long break", .focus, .running(.longBreak, endsAt: later),
            "Focus session done", "Time for a \(PomodoroPhase.longBreak.minutes) min long break.")
        expect(
            "focus, then a ready long break", .focus, .ready(.longBreak),
            "Focus session done", "Your \(PomodoroPhase.longBreak.minutes) min long break is waiting in the menu bar.")
        expect("short break", .shortBreak, .idle, "Break over", "Ready for the next focus session.")
        expect("long break", .longBreak, .idle, "Long break over", "Cycle complete. Start a new one when you're ready.")
    }

    // MARK: Menu bar

    private static func statusItemFollowsTimer() {
        recorder.reset()
        let clock = TestClock()
        let timer = makeTimer(clock)
        let item = PomodoroStatusItem(timer: timer)
        timer.connect(to: item)

        check("status item: hidden while idle", !item.isShown)

        timer.startFocus()
        check("status item: shown once a focus session starts", item.isShown)
        check(
            "status item: focus shows the timer symbol", item.symbolName == "timer",
            "got \(item.symbolName ?? "nil")")
        check(
            "status item: title starts at the focus length", item.buttonTitle == title(Config.pomodoroFocus),
            "got \(item.buttonTitle ?? "nil")")
        clock.advance(10)
        timer.tickForSelfTest()
        check(
            "status item: title counts down", item.buttonTitle == title(Config.pomodoroFocus - 10),
            "got \(item.buttonTitle ?? "nil")")
        check(
            "status item: menu offers Pause Focus, Skip to Break and Stop Pomodoro",
            ["Pause Focus", "Skip to Break", "Stop Pomodoro"].allSatisfy { item.menuTitles.contains($0) },
            "menu is \(item.menuTitles)")
        check(
            "status item: the first action is Pause Focus", item.menuTitles.dropFirst(2).first == "Pause Focus",
            "menu is \(item.menuTitles)")
        check(
            "status item: status line says when focus ends",
            item.menuTitles.first?.hasPrefix("Focus 1 of \(Config.pomodoroSessionsBeforeLongBreak) · ends at ") == true,
            "got \(item.menuTitles.first ?? "nil")")
        check("status item: not dimmed while running", !item.appearsDisabled)

        perform(item, "Pause Focus")
        check("status item: Pause Focus pauses the timer", timer.state.isPaused, "state is \(timer.state)")
        check(
            "status item: paused menu offers Resume Focus", item.menuTitles.contains("Resume Focus"),
            "menu is \(item.menuTitles)")
        check("status item: dimmed while paused", item.appearsDisabled)
        check(
            "status item: status line says paused", item.menuTitles.first?.contains("paused") == true,
            "got \(item.menuTitles.first ?? "nil")")

        perform(item, "Resume Focus")
        check(
            "status item: Resume Focus runs the timer again",
            timer.state
                == .running(
                    .focus, endsAt: clock.date.addingTimeInterval(Config.pomodoroFocus - 10)), "state is \(timer.state)"
        )
        check("status item: not dimmed after resuming", !item.appearsDisabled)

        perform(item, "Skip to Break")
        check(
            "status item: Skip to Break starts the break", timer.state.phase == .shortBreak, "state is \(timer.state)")
        check(
            "status item: a break shows the cup symbol", item.symbolName == "cup.and.saucer",
            "got \(item.symbolName ?? "nil")")
        if Config.pomodoroAutoStartBreaks {
            check(
                "status item: a running break offers Pause Break and Start Focus Now",
                item.menuTitles.contains("Pause Break") && item.menuTitles.contains("Start Focus Now"),
                "menu is \(item.menuTitles)")
        } else {
            let minutes = PomodoroPhase.shortBreak.minutes
            check("status item: the break waits", timer.state == .ready(.shortBreak), "state is \(timer.state)")
            check(
                "status item: a waiting break says Start Break", item.buttonTitle == " Start Break",
                "got \(item.buttonTitle ?? "nil")")
            check("status item: a waiting break isn't dimmed", !item.appearsDisabled)
            check(
                "status item: a waiting break's status line says what's next",
                item.menuTitles.first
                    == "Focus 1 of \(Config.pomodoroSessionsBeforeLongBreak) done · \(minutes) min short break up next",
                "got \(item.menuTitles.first ?? "nil")")
            check(
                "status item: a waiting break offers Start and Skip Break",
                item.menuTitles.contains("Start \(minutes) min Break")
                    && item.menuTitles.contains("Skip Break, Start Focus"), "menu is \(item.menuTitles)")
            perform(item, "Start \(minutes) min Break")
            check(
                "status item: Start Break runs the break",
                timer.state == .running(.shortBreak, endsAt: clock.date.addingTimeInterval(Config.pomodoroShortBreak)),
                "state is \(timer.state)")
            check(
                "status item: a running break shows its clock",
                item.buttonTitle == title(Config.pomodoroShortBreak), "got \(item.buttonTitle ?? "nil")")
        }
        clock.advance(10)
        timer.tickForSelfTest()
        perform(item, "Pause Break")
        check(
            "status item: a paused break offers Start Break", item.menuTitles.contains("Start Break"),
            "menu is \(item.menuTitles)")
        perform(item, "Start Break")
        check("status item: Start Break runs the paused break again", !timer.state.isPaused, "state is \(timer.state)")
        perform(item, "Pause Break")
        perform(item, "Start Focus Now")
        check(
            "status item: Start Focus Now replaces the break with focus 2",
            timer.state == .running(.focus, endsAt: clock.date.addingTimeInterval(Config.pomodoroFocus))
                && timer.completedFocusSessions == 1, "state is \(timer.state)")
        check(
            "alert: skipping plays no sound and posts nothing",
            recorder.sounds.isEmpty && recorder.notifications.isEmpty)

        perform(item, "Stop Pomodoro")
        check("status item: Stop makes the timer idle", timer.state == .idle, "state is \(timer.state)")
        check("status item: removed when idle", !item.isShown)
        check(
            "alert: stopping plays no sound and posts nothing",
            recorder.sounds.isEmpty && recorder.notifications.isEmpty)
    }

    // MARK: Start Break in the notification

    private static func startBreakButton() {
        recorder.reset()
        let clock = TestClock()
        let timer = makeTimer(clock)
        let item = PomodoroStatusItem(timer: timer)
        timer.connect(to: item)

        timer.startFocus()
        clock.advance(Config.pomodoroFocus + 1)
        timer.tickForSelfTest()
        if let note = recorder.notifications.last {
            check(
                "Start Break: offered when the break waits, not when it starts by itself",
                note.startBreak == !Config.pomodoroAutoStartBreaks, "startBreak \(note.startBreak)")
        }
        if case .ready = timer.state {
            check("Start Break: starts a waiting break", PomodoroAlert.startReadyBreak(on: timer))
            check(
                "Start Break: the break runs its whole length",
                timer.state == .running(.shortBreak, endsAt: clock.date.addingTimeInterval(Config.pomodoroShortBreak)),
                "state is \(timer.state)")
        }
        let running = timer.state
        check(
            "Start Break: a second click does nothing",
            !PomodoroAlert.startReadyBreak(on: timer) && timer.state == running, "state is \(timer.state)")
        timer.pause()
        let paused = timer.state
        check(
            "Start Break: doesn't resume a break paused since",
            !PomodoroAlert.startReadyBreak(on: timer) && timer.state == paused, "state is \(timer.state)")

        clock.advance(Config.pomodoroShortBreak * 2)
        timer.resume()
        clock.advance(Config.pomodoroShortBreak + 1)
        timer.tickForSelfTest()
        if let note = recorder.notifications.last {
            check("Start Break: not offered when a break ends", !note.startBreak, note.title)
        }
        timer.stop()
        check("Start Break: the menu bar item goes with the timer", !item.isShown)
    }

    // MARK: Timer face

    private static func menuFace() {
        let total = Config.pomodoroSessionsBeforeLongBreak
        let short = PomodoroPhase.shortBreak
        let later = Date(timeIntervalSince1970: 1_800_000_000)
        func face(_ state: PomodoroState, _ left: TimeInterval, _ length: TimeInterval, done: Int = 1) -> String {
            var endTime: String?
            if case .running = state { endTime = "14:32" }
            let content = PomodoroMenuContent(
                state: state, remaining: left, phaseLength: length, completedFocusSessions: done, endTime: endTime)
            guard let content else { return "nil" }
            let percent = Int((content.progress * 100).rounded())
            return [content.clock, content.badge, "\(content.tint)", "\(percent)%", content.subtitle, content.cycle]
                .joined(separator: " | ")
        }
        func expect(_ name: String, _ got: String, _ wanted: String) {
            check("face: \(name)", got == wanted, "got \(got)")
        }
        let one = "●" + String(repeating: "○", count: total - 1)

        expect("none while idle", face(.idle, 0, 0), "nil")
        expect(
            "running focus", face(.running(.focus, endsAt: later), 1125, 1500),
            "18:45 | FOCUS 2 OF \(total) | focus | 25% | Ends at 14:32 | \(one)")
        expect(
            "a typed 50 min session fills by its own length", face(.running(.focus, endsAt: later), 2400, 3000),
            "40:00 | FOCUS 2 OF \(total) | focus | 20% | Ends at 14:32 | \(one)")
        expect(
            "a paused focus session is grey and says what's next", face(.paused(.focus, remaining: 600), 600, 1500),
            "10:00 | PAUSED | neutral | 60% | Focus 2 of \(total), then a \(short.minutes) min short break | \(one)")
        expect(
            "a waiting break is green, empty and ready",
            face(.ready(short), short.duration, short.duration),
            "\(PomodoroTimer.format(short.duration)) | SHORT BREAK | rest | 0% | Ready when you are | \(one)")
        expect(
            "a running break says when focus is back", face(.running(short, endsAt: later), 150, 300),
            "2:30 | SHORT BREAK | rest | 50% | Back to focus at 14:32 | \(one)")
        expect(
            "a paused long break", face(.paused(.longBreak, remaining: 60), 60, 600, done: total),
            "1:00 | PAUSED | neutral | 90% | Long break, then a new cycle | \(String(repeating: "●", count: total))")

        // Through the status item, with the timer's phase length.
        let clock = TestClock()
        let timer = makeTimer(clock)
        let item = PomodoroStatusItem(timer: timer)
        timer.connect(to: item)
        timer.startFocus(minutes: 50)
        check("face: the timer keeps a typed length", timer.phaseLength == 3000, "\(timer.phaseLength)")
        clock.advance(600)
        timer.tickForSelfTest()
        check("face: not filled while the menu is closed", item.faceForSelfTest.contentForSelfTest == nil)
        item.openForSelfTest()
        let shown = item.faceForSelfTest.contentForSelfTest
        let progress = shown?.progress ?? -1
        check("face: the menu shows the running session", shown?.clock == "40:00", shown?.clock ?? "nil")
        check("face: and how much has gone by", abs(progress - 0.2) < 0.0001, "\(progress)")
        clock.advance(1)
        timer.tickForSelfTest()
        check(
            "face: it follows the clock while open", item.faceForSelfTest.contentForSelfTest?.clock == "39:59",
            item.faceForSelfTest.contentForSelfTest?.clock ?? "nil")
        SelfTest.render(item.faceForSelfTest, as: "pomodoro-menu-focus")
        timer.skip()
        check("face: a break takes its own length", timer.phaseLength == short.duration, "\(timer.phaseLength)")
        SelfTest.render(item.faceForSelfTest, as: "pomodoro-menu-break")
        item.closeForSelfTest()
        timer.stop()
    }

    // MARK: Phase ends

    private static func naturalPhaseEnds() {
        recorder.reset()
        let clock = TestClock()
        let timer = makeTimer(clock)
        let item = PomodoroStatusItem(timer: timer)
        timer.connect(to: item)

        timer.startFocus()
        clock.advance(Config.pomodoroFocus + 1)
        timer.tickForSelfTest()
        let breakState: PomodoroState =
            Config.pomodoroAutoStartBreaks
            ? .running(.shortBreak, endsAt: clock.date.addingTimeInterval(Config.pomodoroShortBreak))
            : .ready(.shortBreak)
        check("phase end: focus leads to a short break", timer.state == breakState, "state is \(timer.state)")
        check(
            "phase end: focus plays the sound once", recorder.sounds == [Config.pomodoroSound],
            "sounds \(recorder.sounds)")
        check(
            "phase end: focus posts \(notificationsPerAlert) notification(s)",
            recorder.notifications.count == notificationsPerAlert, "got \(recorder.notifications.count)")
        if let note = recorder.notifications.last {
            let expected = PomodoroAlert.messageForSelfTest(ended: .focus, next: timer.state)
            check(
                "phase end: focus notification text", note.title == expected.title && note.body == expected.body,
                "got \"\(note.title)\" / \"\(note.body)\"")
        }
        timer.tickForSelfTest()
        check(
            "phase end: the next tick doesn't alert again", recorder.sounds.count == 1,
            "sounds \(recorder.sounds)")

        if Config.pomodoroAutoStartBreaks {
            clock.advance(Config.pomodoroShortBreak + 1)
            timer.tickForSelfTest()
            check("phase end: a short break leads to idle", timer.state == .idle, "state is \(timer.state)")
            check("phase end: a short break plays the sound", recorder.sounds.count == 2, "sounds \(recorder.sounds)")
            if notificationsPerAlert > 0 {
                check(
                    "phase end: short break notification says Break over",
                    recorder.notifications.last?.title == "Break over",
                    "got \(recorder.notifications.last?.title ?? "nil")")
            }
        }

        // A whole cycle: the last focus session leads to the long break.
        timer.stop()
        recorder.reset()
        for _ in 0..<Config.pomodoroSessionsBeforeLongBreak {
            timer.startFocus()
            clock.advance(Config.pomodoroFocus + 1)
            timer.tickForSelfTest()
        }
        check(
            "phase end: focus \(Config.pomodoroSessionsBeforeLongBreak) leads to the long break",
            timer.state.phase == .longBreak, "state is \(timer.state)")
        check(
            "phase end: one sound per focus session",
            recorder.sounds.count == Config.pomodoroSessionsBeforeLongBreak, "sounds \(recorder.sounds)")
        if notificationsPerAlert > 0 {
            check(
                "phase end: the last focus notification mentions the long break",
                recorder.notifications.last?.body.contains("long break") == true,
                "got \(recorder.notifications.last?.body ?? "nil")")
        }
        if Config.pomodoroAutoStartBreaks {
            clock.advance(Config.pomodoroLongBreak + 1)
            timer.tickForSelfTest()
            check("phase end: the long break leads to idle", timer.state == .idle, "state is \(timer.state)")
            check(
                "phase end: the long break resets the cycle", timer.completedFocusSessions == 0,
                "count \(timer.completedFocusSessions)")
            if notificationsPerAlert > 0 {
                check(
                    "phase end: long break notification says Long break over",
                    recorder.notifications.last?.title == "Long break over",
                    "got \(recorder.notifications.last?.title ?? "nil")")
            }
        }
        timer.stop()
    }

    /// Pausing after the end has passed (before the tick noticed) finishes
    /// the phase rather than pausing it with time left.
    private static func pauseAfterTheEnd() {
        recorder.reset()
        let clock = TestClock()
        let timer = makeTimer(clock)
        let item = PomodoroStatusItem(timer: timer)
        timer.connect(to: item)

        timer.startFocus()
        clock.advance(Config.pomodoroFocus + 5)
        check("pause after the end: accepted", timer.pause())
        check("pause after the end: the phase finishes", timer.state.phase == .shortBreak, "state is \(timer.state)")
        check("pause after the end: alerts once", recorder.sounds.count == 1, "sounds \(recorder.sounds)")
        timer.stop()
    }

    // MARK: Sleep

    private static func wakeFromSleep() {
        recorder.reset()
        let clock = TestClock()
        let wake = NotificationCenter()
        let timer = makeTimer(clock, wakeNotifications: wake)
        let item = PomodoroStatusItem(timer: timer)
        timer.connect(to: item)

        // Asleep through the end of the session: waking finishes it at once.
        timer.startFocus()
        clock.advance(Config.pomodoroFocus + 30)
        wake.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        check(
            "wake: a session that ended during sleep finishes on wake", timer.state.phase == .shortBreak,
            "state is \(timer.state)")
        if case .running(_, let endsAt) = timer.state {
            check(
                "wake: the break is timed from the wake",
                endsAt == clock.date.addingTimeInterval(Config.pomodoroShortBreak),
                "ends \(endsAt), now \(clock.date)")
        }
        check("wake: alerts once", recorder.sounds.count == 1, "sounds \(recorder.sounds)")
        check(
            "wake: posts \(notificationsPerAlert) notification(s)",
            recorder.notifications.count == notificationsPerAlert, "got \(recorder.notifications.count)")
        timer.tickForSelfTest()
        check("wake: the next tick doesn't alert again", recorder.sounds.count == 1, "sounds \(recorder.sounds)")

        // Asleep for part of a session: waking just updates the countdown.
        recorder.reset()
        timer.startFocus()
        clock.advance(60)
        wake.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        check(
            "wake: a session with time left keeps running",
            timer.state
                == .running(
                    .focus, endsAt: clock.date.addingTimeInterval(Config.pomodoroFocus - 60)), "state is \(timer.state)"
        )
        check(
            "wake: the menu bar shows the time left", item.buttonTitle == title(Config.pomodoroFocus - 60),
            "got \(item.buttonTitle ?? "nil")")
        check("wake: no alert while time is left", recorder.sounds.isEmpty, "sounds \(recorder.sounds)")

        // A paused session isn't touched by waking.
        timer.pause()
        let paused = timer.state
        clock.advance(Config.pomodoroFocus * 2)
        wake.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        check("wake: a paused session stays paused", timer.state == paused, "state is \(timer.state)")

        // Asleep long past the end (overnight): no stale alert, and the break
        // waits paused instead of starting unseen, as after a relaunch.
        timer.stop()
        recorder.reset()
        timer.startFocus()
        clock.advance(Config.pomodoroFocus + Config.pomodoroShortBreak + 60)
        wake.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        check(
            "late wake: the focus session ends quietly", recorder.sounds.isEmpty && recorder.notifications.isEmpty,
            "sounds \(recorder.sounds)")
        check(
            "late wake: the break waits ready", timer.state == .ready(.shortBreak),
            "state is \(timer.state)")
        check(
            "late wake: the focus session still counts", timer.completedFocusSessions == 1,
            "count \(timer.completedFocusSessions)")

        // A break slept through entirely ends quietly too.
        timer.resume()
        clock.advance(Config.pomodoroShortBreak * 2 + 60)
        wake.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        check(
            "late wake: a break slept through ends quietly", timer.state == .idle && recorder.sounds.isEmpty,
            "state is \(timer.state), sounds \(recorder.sounds)")
        timer.stop()
    }

    // MARK: Restore

    private static func restoreFromFile() {
        recorder.reset()
        let clock = TestClock()
        let iso = ISO8601DateFormatter()
        func restored(_ json: String) -> PomodoroTimer {
            let file = SelfTest.scratchFile("restore")
            try? Data(json.utf8).write(to: file)
            return makeTimer(clock, file: file)
        }
        func expect(_ name: String, _ json: String, _ state: PomodoroState, count: Int? = nil) {
            let timer = restored(json)
            check("restore: \(name)", timer.state == state, "state is \(timer.state)")
            if let count {
                check(
                    "restore: \(name), cycle count", timer.completedFocusSessions == count,
                    "count \(timer.completedFocusSessions)")
            }
            timer.stop()
        }
        let future = clock.date.addingTimeInterval(600)
        let past = clock.date.addingTimeInterval(-60)
        let farFuture = clock.date.addingTimeInterval(200 * 24 * 3600)
        let longBreakAfter = Config.pomodoroSessionsBeforeLongBreak - 1

        expect(
            "running, end still ahead",
            #"{"phase":"focus","endsAt":"\#(iso.string(from: future))","completedFocusSessions":2}"#,
            .running(.focus, endsAt: future), count: 2)
        expect(
            "running, ended while quit: the break waits ready",
            #"{"phase":"focus","endsAt":"\#(iso.string(from: past))","completedFocusSessions":1}"#,
            .ready(.shortBreak), count: 2)
        expect(
            "running, ended while quit: the long break when due",
            #"{"phase":"focus","endsAt":"\#(iso.string(from: past))","completedFocusSessions":\#(longBreakAfter)}"#,
            .ready(.longBreak))
        expect(
            "running break, ended while quit: idle",
            #"{"phase":"shortBreak","endsAt":"\#(iso.string(from: past))","completedFocusSessions":1}"#,
            .idle)
        expect(
            "paused",
            #"{"phase":"shortBreak","remaining":120,"completedFocusSessions":1}"#,
            .paused(.shortBreak, remaining: 120), count: 1)
        expect(
            "ready: neither an end nor time left",
            #"{"phase":"shortBreak","completedFocusSessions":1,"phaseLength":300}"#,
            .ready(.shortBreak), count: 1)
        for saved in [0, 1, 99999] {
            let timer = restored(#"{"phase":"shortBreak","completedFocusSessions":1,"phaseLength":\#(saved)}"#)
            check(
                "restore: a ready break takes Config's length, not a saved \(saved)",
                timer.phaseLength == Config.pomodoroShortBreak, "\(timer.phaseLength)")
            timer.stop()
        }
        let fullBreak = Int(Config.pomodoroShortBreak)
        expect(
            "an older build's waiting break, paused at its full length, reads as ready",
            #"{"phase":"shortBreak","remaining":\#(fullBreak),"completedFocusSessions":1}"#,
            .ready(.shortBreak), count: 1)
        expect(
            "a break paused at its full length with a saved length stays paused",
            #"{"phase":"shortBreak","remaining":\#(fullBreak),"completedFocusSessions":1,"phaseLength":\#(fullBreak)}"#,
            .paused(.shortBreak, remaining: Config.pomodoroShortBreak), count: 1)
        expect(
            "end too far ahead: idle",
            #"{"phase":"focus","endsAt":"\#(iso.string(from: farFuture))","completedFocusSessions":0}"#,
            .idle)
        expect("paused, too long: idle", #"{"phase":"focus","remaining":10000000,"completedFocusSessions":0}"#, .idle)
        expect("paused, negative: idle", #"{"phase":"focus","remaining":-5,"completedFocusSessions":0}"#, .idle)
        expect("paused, zero: idle", #"{"phase":"focus","remaining":0,"completedFocusSessions":0}"#, .idle)
        expect(
            "both an end and time left: idle",
            #"{"phase":"focus","endsAt":"\#(iso.string(from: future))","remaining":60,"completedFocusSessions":0}"#,
            .idle)
        expect("unknown phase: idle", #"{"phase":"nap","remaining":60,"completedFocusSessions":0}"#, .idle, count: 0)
        expect("corrupt JSON: idle", "{not json", .idle, count: 0)
        expect(
            "cycle count too high: clamped",
            #"{"phase":"focus","remaining":60,"completedFocusSessions":99}"#,
            .paused(.focus, remaining: 60), count: Config.pomodoroSessionsBeforeLongBreak)
        expect(
            "cycle count negative: clamped",
            #"{"phase":"focus","remaining":60,"completedFocusSessions":-3}"#,
            .paused(.focus, remaining: 60), count: 0)

        let missing = makeTimer(clock, file: SelfTest.scratchFile("missing"))
        check("restore: no file: idle", missing.state == .idle, "state is \(missing.state)")

        // What the timer saves, a new one reads back.
        let file = SelfTest.scratchFile("roundtrip")
        let first = makeTimer(clock, file: file)
        first.startFocus(minutes: 10)
        let running = first.state
        check(
            "restore: a running session survives a relaunch", makeTimer(clock, file: file).state == running,
            "saved \(running)")
        clock.advance(30)
        first.pause()
        let paused = first.state
        let second = makeTimer(clock, file: file)
        check(
            "restore: a paused session survives a relaunch", second.state == paused,
            "saved \(paused), read \(second.state)")
        first.skip()
        let ready = first.state
        let third = makeTimer(clock, file: file)
        check(
            "restore: the phase after it survives a relaunch, ready or running", third.state == ready,
            "saved \(ready), read \(third.state)")
        third.stop()
        check("restore: plays no alert", recorder.sounds.isEmpty && recorder.notifications.isEmpty)
        first.stop()
        second.stop()
    }

    // MARK: App menu

    /// "Start Pomodoro" in the app's menu is disabled while a session runs,
    /// through NSMenu's own validation.
    private static func startMenuItemValidation() {
        let clock = TestClock()
        let timer = makeTimer(clock)
        let delegate = AppDelegate()
        delegate.useForSelfTest(pomodoro: timer)
        let menu = NSMenu()
        let item = NSMenuItem(title: "Start Pomodoro", action: AppDelegate.startPomodoroAction, keyEquivalent: "")
        item.target = delegate
        menu.addItem(item)

        menu.update()
        check("app menu: Start Pomodoro enabled while idle", item.isEnabled)
        timer.startFocus()
        menu.update()
        check("app menu: Start Pomodoro disabled while running", !item.isEnabled)
        timer.pause()
        menu.update()
        check("app menu: Start Pomodoro disabled while paused", !item.isEnabled)
        timer.stop()
        menu.update()
        check("app menu: Start Pomodoro enabled again after Stop", item.isEnabled)
    }

    // MARK: Relaunch (two processes)

    /// First process: a 1 minute focus session, paused, saved to the scratch
    /// folder's pomodoro.json.
    static func relaunchWrite() {
        let timer = PomodoroTimer()
        timer.stop()
        timer.startFocus(minutes: 1)
        check(
            "relaunch-write: a 1 minute session runs", timer.state.phase == .focus && !timer.state.isPaused,
            "state is \(timer.state)")
        timer.pause()
        check("relaunch-write: paused", timer.state.isPaused, "state is \(timer.state)")
    }

    /// Second process: the paused session is back, and so is its menu bar item.
    static func relaunchRead() {
        let timer = PomodoroTimer()
        let item = PomodoroStatusItem(timer: timer)
        timer.connect(to: item)
        check(
            "relaunch-read: the paused focus session is back", timer.state.phase == .focus && timer.state.isPaused,
            "state is \(timer.state)")
        let remaining = timer.remaining() ?? 0
        check(
            "relaunch-read: the session's typed length is back", timer.phaseLength == 60, "\(timer.phaseLength)")
        check("relaunch-read: about a minute left", remaining > 50 && remaining <= 60, "remaining \(remaining)")
        check("relaunch-read: the menu bar item is back", item.isShown)
        check(
            "relaunch-read: the menu bar shows the time left", [" 1:00", " 0:59"].contains(item.buttonTitle ?? ""),
            "got \(item.buttonTitle ?? "nil")")
        check(
            "relaunch-read: the menu offers Resume Focus", item.menuTitles.contains("Resume Focus"),
            "menu is \(item.menuTitles)")
        timer.stop()
        check("relaunch-read: Stop removes the menu bar item", !item.isShown)
    }

    // MARK: Screenshot

    private static var heldTimer: PomodoroTimer?
    private static var heldItem: PomodoroStatusItem?
    private static var heldAppIcon: NSStatusItem?
    private static var heldTransitItem: TransitStatusItem?

    /// Runs a real focus session for SELFTEST_HOLD_SECONDS (default 15) so
    /// a screenshot can show its menu bar item, next to the app's own
    /// menu bar icon, then exits.
    static func menuBarHold() {
        let timer = PomodoroTimer()
        let item = PomodoroStatusItem(timer: timer)
        timer.connect(to: item)
        timer.startFocus()
        heldTimer = timer
        heldItem = item
        // The app's own menu bar icon too, which AppDelegate would show, so
        // the screenshot has both.
        let appIcon = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        appIcon.button?.image = MenuBarIcon.make()
        heldAppIcon = appIcon
        // The transit item during an incident, so the screenshot shows its dot.
        let transit = TransitProvider()
        transit.setAlertsForSelfTest(
            TransitAlerts(
                alerts: [TransitAlert(id: "hold", planned: false, category: "Delays", header: "Delays", routes: [])],
                fetchedAt: Date()
            ))
        heldTransitItem = TransitStatusItem(provider: transit) {}
        let seconds = Double(ProcessInfo.processInfo.environment["SELFTEST_HOLD_SECONDS"] ?? "") ?? 15
        SelfTest.log("HOLDING \(item.buttonTitle ?? "nil") for \(Int(seconds)) s")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            MainActor.assumeIsolated {
                let shown = heldItem?.isShown ?? false
                let title = heldItem?.buttonTitle ?? "nil"
                let iconShown = heldAppIcon?.isVisible == true && heldAppIcon?.button?.image != nil
                heldTimer?.stop()
                check("menubar-hold: the item was still shown, reading \(title)", shown)
                check("menubar-hold: the app's menu bar icon was shown", iconShown)
                check(
                    "menubar-hold: the transit item showed its dot",
                    heldTransitItem?.badgeShownForSelfTest == (Config.transitAlertCheckInterval != nil))
                SelfTest.finish()
            }
        }
    }
}
