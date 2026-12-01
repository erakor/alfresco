// PomodoroAlert.swift
//
// What happens when a pomodoro phase runs out: a sound every time, and a
// macOS notification when the app runs as a bundle (build/Launcher.app).
// When the break after a focus session waits for a click, the notification
// has a Start Break button.

import AppKit
import UserNotifications

/// Where an alert's sound and notification go. The app uses
/// SystemPomodoroAlertSink; the self-test records them instead.
@MainActor
protocol PomodoroAlertSink: AnyObject {
    func playSound(named name: String)
    /// `startBreak`: the notification offers Start Break.
    func notify(title: String, body: String, startBreak: Bool)
}

/// NSSound and UNUserNotificationCenter.
@MainActor
final class SystemPomodoroAlertSink: PomodoroAlertSink {
    func playSound(named name: String) {
        NSSound(named: NSSound.Name(name))?.play()
    }

    func notify(title: String, body: String, startBreak: Bool) {
        PomodoroAlert.post(title: title, body: body, startBreak: startBreak)
    }
}

enum PomodoroAlert {
    @MainActor private static var didRequestPermission = false
    @MainActor static var sink: PomodoroAlertSink = SystemPomodoroAlertSink()
    /// Kept here: the notification center holds its delegate weakly.
    @MainActor private static var delegate: PomodoroNotificationDelegate?

    /// The notification category whose button starts the waiting break.
    fileprivate static let readyBreakCategory = "pomodoro.readyBreak"
    fileprivate static let startBreakAction = "pomodoro.startBreak"

    /// UNUserNotificationCenter needs an app bundle; in a plain binary built
    /// with swiftc it raises an exception, so notifications are skipped there.
    private static var notificationsAvailable: Bool { Bundle.main.bundleIdentifier != nil }

    /// Asks once per launch for permission to post notifications (macOS only
    /// shows the prompt the first time). Called when a session starts, so the
    /// prompt comes up when you start a timer rather than at launch.
    @MainActor
    static func requestPermission() {
        guard notificationsAvailable, !didRequestPermission else { return }
        didRequestPermission = true
        // Kept out of main-actor code: the completion handler runs on a
        // background queue.
        requestAuthorization()
    }

    /// Registers the Start Break button and what it does, at launch, so a
    /// click that relaunches the app or comes later still reaches it.
    @MainActor
    static func registerActions(startBreak: @escaping @MainActor () -> Void) {
        guard notificationsAvailable else { return }
        let center = UNUserNotificationCenter.current()
        let delegate = PomodoroNotificationDelegate(startBreak: startBreak)
        self.delegate = delegate
        center.delegate = delegate
        let action = UNNotificationAction(identifier: startBreakAction, title: "Start Break", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: readyBreakCategory, actions: [action], intentIdentifiers: [])
        ])
    }

    /// What Start Break does: starts the break only while it still waits
    /// (it may have been started, skipped or stopped from the menu since).
    @MainActor
    @discardableResult
    static func startReadyBreak(on timer: PomodoroTimer) -> Bool {
        guard case .ready(let phase) = timer.state, phase.isBreak else { return false }
        return timer.resume()
    }

    /// `phase` just ran out; `next` is the timer's state now.
    @MainActor
    static func play(ended phase: PomodoroPhase, next: PomodoroState) {
        sink.playSound(named: Config.pomodoroSound)
        guard notificationsAvailable else { return }
        let text = message(ended: phase, next: next)
        var startBreak = false
        if case .ready(let nextPhase) = next { startBreak = nextPhase.isBreak }
        sink.notify(title: text.title, body: text.body, startBreak: startBreak)
    }

    private static func message(ended phase: PomodoroPhase, next: PomodoroState) -> (title: String, body: String) {
        switch phase {
        case .focus:
            guard let breakPhase = next.phase else { return ("Focus session done", "") }
            let minutes = breakPhase.minutes
            let kind = breakPhase == .longBreak ? "long break" : "break"
            if case .ready = next {
                return ("Focus session done", "Your \(minutes) min \(kind) is waiting in the menu bar.")
            }
            return ("Focus session done", "Time for a \(minutes) min \(kind).")
        case .shortBreak:
            return ("Break over", "Ready for the next focus session.")
        case .longBreak:
            return ("Long break over", "Cycle complete. Start a new one when you're ready.")
        }
    }

    #if SELFTEST
        static var notificationsAvailableForSelfTest: Bool { notificationsAvailable }
        static func messageForSelfTest(ended phase: PomodoroPhase, next: PomodoroState) -> (title: String, body: String)
        {
            message(ended: phase, next: next)
        }
    #endif

    private static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, error in
            if let error { NSLog("Launcher: pomodoro notifications are unavailable: \(error)") }
        }
    }

    /// The sound is played separately, so the notification has none. One
    /// identifier, so a new notification replaces the previous one.
    fileprivate static func post(title: String, body: String, startBreak: Bool) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if startBreak { content.categoryIdentifier = readyBreakCategory }
        let request = UNNotificationRequest(identifier: "pomodoro", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { NSLog("Launcher: could not post the pomodoro notification: \(error)") }
        }
    }
}

/// Runs Start Break, and shows the banner even while the app is in front
/// (an accessory app is, while one of its alerts is up).
@MainActor
private final class PomodoroNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    private let startBreak: @MainActor () -> Void

    init(startBreak: @escaping @MainActor () -> Void) {
        self.startBreak = startBreak
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.actionIdentifier == PomodoroAlert.startBreakAction {
            Task { @MainActor in self.startBreak() }
        }
        completionHandler()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list])
    }
}
